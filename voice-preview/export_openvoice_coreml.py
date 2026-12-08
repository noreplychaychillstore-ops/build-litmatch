"""Export and benchmark the OpenVoice V2 conversion window without user audio."""

import argparse
import json
import sys
import time
from pathlib import Path

import numpy as np
import torch
from torch import nn
from torch.nn.utils import remove_weight_norm
from torch.nn.utils.weight_norm import WeightNorm


class ConversionWindow(nn.Module):
    def __init__(self, voice):
        super().__init__()
        self.encoder = voice.enc_q
        self.flow = voice.flow
        self.decoder = voice.dec
        self.zero_g = voice.zero_g

    def forward(self, spectrum, source, target, noise=None):
        mask = torch.ones_like(spectrum[:, :1, :])
        features = self.encoder.pre(spectrum)
        features = self.encoder.enc(features, mask, g=torch.zeros_like(source) if self.zero_g else source)
        mean, log_scale = self.encoder.proj(features).chunk(2, dim=1)
        encoded = mean if noise is None else mean + noise * 0.3 * log_scale.exp()
        latent = self.flow(encoded, mask, g=source)
        result = self.flow(latent, mask, g=target, reverse=True)
        return self.decoder(result, g=torch.zeros_like(target) if self.zero_g else target)


class VoiceEmbedding(nn.Module):
    def __init__(self, encoder):
        super().__init__()
        self.encoder = encoder

    def forward(self, spectrum):
        return self.encoder(spectrum.transpose(1, 2)).unsqueeze(-1)


def load_model(source, weights):
    sys.path.insert(0, str(source.resolve()))
    from openvoice.models import SynthesizerTrn

    config = json.loads((weights / "config.json").read_text(encoding="utf-8"))
    with torch.device("meta"):
        model = SynthesizerTrn(0, 513, n_speakers=0, **config["model"]).eval()
    state = torch.load(weights / "checkpoint.pth", map_location="cpu", weights_only=True, mmap=True)
    model.load_state_dict(state["model"], strict=True, assign=True)
    with torch.no_grad():
        for layer in model.modules():
            for hook in list(layer._forward_pre_hooks.values()):
                if isinstance(hook, WeightNorm):
                    remove_weight_norm(layer, hook.name)
    return model


def test_inputs(voice, frames):
    generator = torch.Generator().manual_seed(13)
    source = torch.rand((1, 513, 220), generator=generator).square()
    target = torch.rand((1, 513, 220), generator=generator).square() * 0.6
    window = source[:, :, :frames].contiguous()
    return window, voice.ref_enc(source.transpose(1, 2)).unsqueeze(-1), voice.ref_enc(target.transpose(1, 2)).unsqueeze(-1)


def traceable_gate(input_a, input_b, _channels):
    # The original TorchScript converts a tensor to an integer slice bound.
    # Both gates always consume half the channels, so use a fixed split.
    tanh_input, sigmoid_input = (input_a + input_b).chunk(2, dim=1)
    return tanh_input.tanh() * sigmoid_input.sigmoid()


def trace_window(converter, inputs):
    from openvoice import commons

    original_gate = commons.fused_add_tanh_sigmoid_multiply
    commons.fused_add_tanh_sigmoid_multiply = traceable_gate
    try:
        return torch.jit.trace(converter, inputs)
    finally:
        commons.fused_add_tanh_sigmoid_multiply = original_gate


def export_preview_models(voice, outputs):
    import coremltools as ct

    outputs.mkdir(parents=True, exist_ok=True)
    torch.manual_seed(42)
    with torch.inference_mode():
        inputs = test_inputs(voice, 220) + (torch.randn((1, 192, 220)),)
        converter = ConversionWindow(voice).eval()
        traced_window = trace_window(converter, inputs)
        ref_input = torch.rand((1, 513, 430)).square()
        encoder = VoiceEmbedding(voice.ref_enc).eval()
        traced_ref = torch.jit.trace(encoder, (ref_input,))
        models = (
            ("OpenVoiceConvert", "waveform", traced_window, ("spectrum", "source", "target", "noise"), inputs),
            ("OpenVoiceEmbed", "embedding", traced_ref, ("spectrum",), (ref_input,)),
        )
        for name, result, graph, names, values in models:
            model = ct.convert(graph, source="pytorch", convert_to="mlprogram",
                               minimum_deployment_target=ct.target.iOS16,
                               inputs=[ct.TensorType(name=key, shape=arg.shape, dtype=np.float32)
                                       for key, arg in zip(names, values)],
                               outputs=[ct.TensorType(name=result, dtype=np.float32)],
                               compute_precision=ct.precision.FLOAT16)
            expected = graph(*values).numpy().ravel()
            converted = model.predict(dict(zip(names, [arg.numpy() for arg in values])))[result].ravel()
            assert converted.shape == expected.shape and np.isfinite(converted).all()
            correlation = float(np.dot(converted, expected) / (np.linalg.norm(converted) * np.linalg.norm(expected)))
            assert correlation > 0.95, (name, correlation)
            print(f"{name}: Core ML output matches Torch; waveform/feature correlation {correlation:.4f}", flush=True)
            model.save(str(outputs / f"{name}.mlpackage"))


def export_profile(voice, reference, output):
    from math import gcd

    import soundfile as sf
    from scipy.signal import resample_poly
    from openvoice.mel_processing import spectrogram_torch

    audio, rate = sf.read(reference, dtype="float32", always_2d=True)
    factor = gcd(rate, 22050)
    mono = resample_poly(audio.mean(axis=1), 22050 // factor, rate // factor)
    with torch.inference_mode():
        spectrum = spectrogram_torch(torch.from_numpy(mono)[None, :], 1024, 22050, 256, 1024, center=False)
        profile = voice.ref_enc(spectrum[:, :, :430].transpose(1, 2)).numpy().astype("<f4")
    assert profile.shape == (1, 256) and np.isfinite(profile).all()
    output.write_bytes(profile.tobytes())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("weights", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--frames", type=int, choices=(33, 48), default=48)
    parser.add_argument("--trace-only", action="store_true")
    parser.add_argument("--preview-models", action="store_true")
    parser.add_argument("--reference-profile", type=Path)
    args = parser.parse_args()

    torch.set_num_threads(3)
    voice = load_model(args.source, args.weights)
    if args.reference_profile:
        export_profile(voice, args.reference_profile, args.output)
        return
    if args.preview_models:
        export_preview_models(voice, args.output)
        return
    convert = ConversionWindow(voice).eval()
    with torch.inference_mode():
        inputs = test_inputs(voice, args.frames)
        original = voice.voice_conversion(inputs[0], torch.tensor([args.frames]), inputs[1], inputs[2], tau=0)[0]
        traced = trace_window(convert, inputs)
        expected = traced(*inputs)
        torch.testing.assert_close(expected, original, atol=1e-5, rtol=1e-4)
    print(f"Verified OpenVoice trace for a {args.frames}-frame window", flush=True)
    if args.trace_only:
        return

    import coremltools as ct

    names = ("spectrum", "source", "target")
    model = ct.convert(traced, source="pytorch", convert_to="mlprogram",
                       minimum_deployment_target=ct.target.iOS16,
                       inputs=[ct.TensorType(name=name, shape=value.shape, dtype=np.float32)
                               for name, value in zip(names, inputs)],
                       outputs=[ct.TensorType(name="waveform", dtype=np.float32)],
                       compute_precision=ct.precision.FLOAT16)
    model.save(str(args.output))
    values = {name: value.numpy() for name, value in zip(names, inputs)}
    expected = expected.numpy().ravel()
    predicted = model.predict(values)["waveform"].ravel()
    assert predicted.shape == expected.shape and np.isfinite(predicted).all()
    similarity = float(np.dot(predicted, expected) / (np.linalg.norm(predicted) * np.linalg.norm(expected)))
    print(f"Core ML waveform correlation with PyTorch: {similarity:.4f}", flush=True)
    assert similarity > 0.95
    elapsed = []
    for _ in range(25):
        start = time.perf_counter()
        model.predict(values)
        elapsed.append((time.perf_counter() - start) * 1000)
    p50, p95 = np.percentile(elapsed[3:], [50, 95])
    print(f"Core ML {args.frames} frames: median {p50:.1f} ms, p95 {p95:.1f} ms on macOS", flush=True)


if __name__ == "__main__":
    main()
