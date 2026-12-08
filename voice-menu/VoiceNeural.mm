#import "VoiceNeural.h"
#include "VoiceClarity.h"
#include "VoiceNeuralAudio.h"

#import <AVFoundation/AVFoundation.h>
#import <CoreML/CoreML.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach-o/getsect.h>

#include "signalsmith-linear/fft.h"
#include <algorithm>
#include <array>
#include <cmath>
#include <cstring>
#include <random>
#include <vector>

namespace {

using namespace lm::voice;
constexpr int EmbeddingSize = 256, LatentChannels = 192;

NSString *const ConvertName = @"OpenVoiceConvert";
NSString *const EmbedName = @"OpenVoiceEmbed";

struct Archive {
    const uint8_t *data = nullptr;
    size_t size = 0;
};

Archive ModelArchive() {
    Dl_info info{};
    if (!dladdr(reinterpret_cast<const void *>(&LMRenderReferencePCM), &info)) return {};
    auto *header = static_cast<const mach_header_64 *>(info.dli_fbase);
    const auto *section = getsectbynamefromheader_64(header, "__DATA", "__lm_openvoice");
    if (!section) return {};
    for (uint32_t index = 0; index < _dyld_image_count(); ++index) {
        if (_dyld_get_image_header(index) == reinterpret_cast<const mach_header *>(header)) {
            auto address = section->addr + _dyld_get_image_vmaddr_slide(index);
            return {reinterpret_cast<const uint8_t *>(address), size_t(section->size)};
        }
    }
    return {};
}

uint32_t ReadWord(const uint8_t *p) {
    return uint32_t(p[0]) | uint32_t(p[1]) << 8 | uint32_t(p[2]) << 16 | uint32_t(p[3]) << 24;
}

constexpr size_t ProfileOffset = 12, ProfileBytes = EmbeddingSize * sizeof(float);

bool ReadArchive(Archive archive, NSURL *folder, NSError **error) {
    if (archive.size < ProfileOffset + ProfileBytes || std::memcmp(archive.data, "LMVOICE1", 8) != 0) return false;
    NSFileManager *files = NSFileManager.defaultManager;
    uint32_t count = ReadWord(archive.data + 8);
    size_t offset = ProfileOffset + ProfileBytes;
    if (count == 0 || count > 128) return false;
    for (uint32_t i = 0; i < count; ++i) {
        if (archive.size - offset < 8) return false;
        uint32_t pathSize = ReadWord(archive.data + offset), length = ReadWord(archive.data + offset + 4);
        offset += 8;
        if (!pathSize || pathSize > archive.size - offset || length > archive.size - offset - pathSize) return false;
        NSString *path = [[NSString alloc] initWithBytes:archive.data + offset length:pathSize encoding:NSUTF8StringEncoding];
        if (!path || (![path hasPrefix:@"OpenVoiceConvert.mlpackage/"] && ![path hasPrefix:@"OpenVoiceEmbed.mlpackage/"]) ||
            [path.pathComponents containsObject:@".."] || [path containsString:@"\\"]) return false;
        NSURL *destination = [folder URLByAppendingPathComponent:path];
        if (![files createDirectoryAtURL:destination.URLByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:error]) return false;
        NSData *data = [NSData dataWithBytesNoCopy:const_cast<uint8_t *>(archive.data + offset + pathSize)
                                            length:length freeWhenDone:NO];
        if (![data writeToURL:destination options:NSDataWritingAtomic error:error]) return false;
        offset += pathSize + length;
    }
    return offset == archive.size;
}

NSURL *CachedModel(NSString *name, NSURL *folder) {
    return [folder URLByAppendingPathComponent:[name stringByAppendingPathExtension:@"mlmodelc"]];
}

bool PrepareModels(Archive archive, NSURL *cache, NSError **error) {
    NSFileManager *files = NSFileManager.defaultManager;
    if ([files fileExistsAtPath:CachedModel(ConvertName, cache).path] &&
        [files fileExistsAtPath:CachedModel(EmbedName, cache).path]) return true;

    NSURL *temp = [files.temporaryDirectory URLByAppendingPathComponent:NSUUID.UUID.UUIDString isDirectory:YES];
    bool success = [files createDirectoryAtURL:cache withIntermediateDirectories:YES attributes:nil error:error] && ReadArchive(archive, temp, error);
    if (success) {
        for (NSString *name in @[ConvertName, EmbedName]) {
            NSURL *source = [temp URLByAppendingPathComponent:[name stringByAppendingPathExtension:@"mlpackage"]];
            NSURL *compiled = [MLModel compileModelAtURL:source error:error];
            NSURL *destination = CachedModel(name, cache);
            if (compiled) {
                [files removeItemAtURL:destination error:NULL];
                success = [files moveItemAtURL:compiled toURL:destination error:error];
                if (!success) [files removeItemAtURL:compiled error:NULL];
            } else {
                success = false;
            }
            if (!success) break;
        }
    }
    [files removeItemAtURL:temp error:NULL];
    return success;
}

bool Resample(const int16_t *input, size_t frames, int inputRate, std::vector<float> &samples, NSError **error) {
    if (inputRate == LMNeuralVoiceRate) {
        samples.assign(input, input + frames);
        for (float &sample : samples) sample /= 32768.0f;
        return true;
    }
    AVAudioFormat *source = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatInt16
        sampleRate:inputRate channels:1 interleaved:NO];
    AVAudioFormat *result = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32
        sampleRate:LMNeuralVoiceRate channels:1 interleaved:NO];
    if (!source || !result) return false;
    AVAudioPCMBuffer *raw = [[AVAudioPCMBuffer alloc] initWithPCMFormat:source frameCapacity:AVAudioFrameCount(frames)];
    size_t capacity = size_t(std::ceil(double(frames) * LMNeuralVoiceRate / inputRate)) + 64;
    AVAudioPCMBuffer *resampled = [[AVAudioPCMBuffer alloc] initWithPCMFormat:result frameCapacity:AVAudioFrameCount(capacity)];
    AVAudioConverter *converter = [[AVAudioConverter alloc] initFromFormat:source toFormat:result];
    if (!raw || !resampled || !converter) return false;
    raw.frameLength = AVAudioFrameCount(frames);
    std::copy_n(input, frames, raw.int16ChannelData[0]);
    __block BOOL supplied = NO;
    AVAudioConverterOutputStatus status = [converter convertToBuffer:resampled error:error
        withInputFromBlock:^AVAudioBuffer *(AVAudioPacketCount, AVAudioConverterInputStatus *state) {
            *state = supplied ? AVAudioConverterInputStatus_EndOfStream : AVAudioConverterInputStatus_HaveData;
            if (supplied) return nil;
            supplied = YES;
            return raw;
        }];
    if (status == AVAudioConverterOutputStatus_Error || !resampled.frameLength) return false;
    const float *pcm = resampled.floatChannelData[0];
    size_t expected = size_t(std::ceil(double(frames) * LMNeuralVoiceRate / inputRate));
    samples.assign(pcm, pcm + std::min(expected, size_t(resampled.frameLength)));
    samples.resize(expected);
    return true;
}

std::vector<float> Spectrogram(const std::vector<float> &pcm) {
    const int sampleCount = int(pcm.size());
    const int frames = (sampleCount + Hop - 1) / Hop;
    const int padding = (FFTSize - Hop) / 2;
    const int reflectionPeriod = std::max(1, 2 * (sampleCount - 1));
    signalsmith::linear::RealFFT<float> fft(FFTSize);
    std::array<float, FFTSize> hann{}, time{};
    std::array<std::complex<float>, FFTSize / 2> bins{};
    for (int i = 0; i < FFTSize; ++i) hann[i] = float(0.5 - 0.5 * std::cos(2 * M_PI * i / FFTSize));
    std::vector<float> spectrum(Bins * frames);
    for (int frame = 0; frame < frames; ++frame) {
        for (int i = 0; i < FFTSize; ++i) {
            int sample = frame * Hop + i - padding;
            if (sample < 0 || sample >= sampleCount) {
                const int reflected = std::abs(sample) % reflectionPeriod;
                sample = std::min(reflected, reflectionPeriod - reflected);
            }
            time[i] = hann[i] * pcm[sample];
        }
        fft.fft(time.data(), bins.data());
        spectrum[frame] = std::sqrt(bins[0].real() * bins[0].real() + 1e-6f);
        for (int bin = 1; bin < Bins - 1; ++bin) spectrum[bin * frames + frame] = std::sqrt(std::norm(bins[bin]) + 1e-6f);
        spectrum[(Bins - 1) * frames + frame] = std::sqrt(bins[0].imag() * bins[0].imag() + 1e-6f);
    }
    return spectrum;
}

MLMultiArray *SpectrumInput(const std::vector<float> &spec, int width, int start, NSError **error) {
    MLMultiArray *array = [[MLMultiArray alloc] initWithShape:@[@1, @(Bins), @(width)] dataType:MLMultiArrayDataTypeFloat32 error:error];
    if (!array) return nil;
    const int frames = int(spec.size()) / Bins;
    const int count = std::min(frames - start, width);
    auto *data = static_cast<float *>(array.dataPointer);
    for (int bin = 0; bin < Bins; ++bin) {
        std::copy_n(spec.data() + bin * frames + start, count, data + bin * width);
        std::fill(data + bin * width + count, data + (bin + 1) * width, 0.001f);
    }
    return array;
}

MLMultiArray *Predict(MLModel *model, NSDictionary *inputs, NSString *key, NSError **error) {
    MLDictionaryFeatureProvider *features = [[MLDictionaryFeatureProvider alloc] initWithDictionary:inputs error:error];
    if (!features) return nil;
    return [[[model predictionFromFeatures:features error:error] featureValueForName:key] multiArrayValue];
}

NSData *RunModels(const std::vector<float> &spec, const std::vector<float> &rms, float peakRMS,
                  const std::vector<float> &original, Archive archive, NSError **error) {
    if (archive.size < ProfileOffset + ProfileBytes) return nil;
    static MLModel *encode = nil, *convert = nil;
    if (!encode || !convert) {
        NSURL *base = [NSFileManager.defaultManager URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject;
        NSURL *cache = [base URLByAppendingPathComponent:@"LMOpenVoiceV2.220.1" isDirectory:YES];
        if (!cache || !PrepareModels(archive, cache, error)) return nil;
        encode = [MLModel modelWithContentsOfURL:CachedModel(EmbedName, cache) error:error];
        convert = encode ? [MLModel modelWithContentsOfURL:CachedModel(ConvertName, cache) error:error] : nil;
        if (!convert) return nil;
    }

    MLMultiArray *enrollment = SpectrumInput(spec, EmbeddingFrames, EnrollmentStart(rms, peakRMS), error);
    if (!enrollment) return nil;
    MLMultiArray *source = Predict(encode, @{@"spectrum": enrollment}, @"embedding", error);
    MLMultiArray *target = [[MLMultiArray alloc] initWithShape:@[@1, @(EmbeddingSize), @1] dataType:MLMultiArrayDataTypeFloat32 error:error];
    MLMultiArray *noise = [[MLMultiArray alloc] initWithShape:@[@1, @(LatentChannels), @(InputFrames)] dataType:MLMultiArrayDataTypeFloat32 error:error];
    if (!source || !target || !noise) return nil;
    std::memcpy(target.dataPointer, archive.data + ProfileOffset, ProfileBytes);

    std::mt19937 seed(42);
    std::normal_distribution<float> gaussian;
    const int frames = int(spec.size()) / Bins;
    const int noiseFrames = std::max(frames, InputFrames);
    std::vector<float> timelineNoise(LatentChannels * noiseFrames);
    for (float &value : timelineNoise) value = NoiseScale * gaussian(seed);

    std::vector<float> result(frames * Hop);
    constexpr int fadeSamples = FadeFrames * Hop;
    for (int start = 0; start < frames; start += OutputFrames - FadeFrames) {
        const Window window = WindowAt(start, frames);
        const int count = window.outputCount * Hop;
        @autoreleasepool {
            MLMultiArray *spectrum = SpectrumInput(spec, InputFrames, window.inputStart, error);
            if (!spectrum) return nil;
            auto *randomSamples = static_cast<float *>(noise.dataPointer);
            // Both predictions at a join use the same latent noise at the same timestamp.
            for (int channel = 0; channel < LatentChannels; ++channel) {
                std::copy_n(timelineNoise.data() + channel * noiseFrames + window.inputStart,
                            InputFrames, randomSamples + channel * InputFrames);
            }
            MLMultiArray *output = Predict(convert, @{@"spectrum": spectrum, @"source": source,
                @"target": target, @"noise": noise}, @"waveform", error);
            const int offset = (start - window.inputStart) * Hop;
            if (output.dataType != MLMultiArrayDataTypeFloat32 ||
                output.shape.lastObject.integerValue < offset + count) return nil;
            const size_t stride = output.strides.lastObject.unsignedIntegerValue;
            const float *rendered = static_cast<const float *>(output.dataPointer) + offset * stride;
            float *destination = result.data() + start * Hop;
            const int blend = start ? fadeSamples : 0;
            for (int i = 0; i < blend; ++i) {
                const float mix = Fade(i);
                destination[i] += mix * (rendered[i * stride] - destination[i]);
            }
            for (int i = blend; i < count; ++i) destination[i] = rendered[i * stride];
        }
        if (start + window.outputCount == frames) break;
    }

    result.resize(original.size());
    const auto gains = QuietGains(rms, peakRMS);
    LMVoiceClarity clarity;
    clarity.reset(LMNeuralVoiceRate);
    float peak = 0.98f;
    for (size_t i = 0; i < result.size(); ++i) {
        const size_t frame = i / Hop;
        const float gain = gains[frame];
        const float next = gains[std::min(frame + 1, gains.size() - 1)];
        result[i] *= gain + (next - gain) * (float(i % Hop) / Hop);
        if (!std::isfinite(result[i])) return nil;
        result[i] = clarity.mix(original[i], result[i]);
        peak = std::max(peak, std::abs(result[i]));
    }
    NSMutableData *pcm = [NSMutableData dataWithLength:result.size() * sizeof(int16_t)];
    auto *samples = static_cast<int16_t *>(pcm.mutableBytes);
    const float scale = 32767.0f * 0.98f / peak;
    for (size_t i = 0; i < result.size(); ++i) samples[i] = int16_t(std::lround(result[i] * scale));
    return pcm;
}

} // namespace

NSData *LMRenderReferencePCM(const int16_t *input, size_t frames, int inputRate, NSError **error) {
    if (!input || inputRate < 8000 || inputRate > 48000 || frames == 0 || frames > size_t(inputRate) * 10) return nil;
    std::vector<float> pcm;
    if (!Resample(input, frames, inputRate, pcm, error)) return nil;
    const auto rms = FrameRMS(pcm);
    const float peakRMS = *std::max_element(rms.begin(), rms.end());
    if (peakRMS < SilenceRMS) return [NSMutableData dataWithLength:pcm.size() * sizeof(int16_t)];
    auto spectrum = Spectrogram(pcm);
    static NSObject *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSObject new]; });
    @synchronized (lock) {
        return RunModels(spectrum, rms, peakRMS, pcm, ModelArchive(), error);
    }
}
