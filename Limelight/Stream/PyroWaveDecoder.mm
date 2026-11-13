//
//  PyroWaveDecoder.mm
//  Moonlight
//
//  The receive path follows the Xbox client's PyroWaveDecoder.cpp.
//

#import "PyroWaveDecoder.h"
#import "Logger.h"

#include "PyroWaveFraming.h"

#include <pyrowave_bitstream.hpp>
#include <pyrowave_metal.h>

#include <string>
#include <vector>

// Plane sets in the output pool. Decode units can arrive in a burst right after
// loss recovery while the frame queue is still full.
static const NSUInteger kPoolCapacity = 8;

// Partial-frame readiness, as upstream and the other Moonlight clients: the two
// coarsest bands must be intact and 90% of the blocks must have arrived.
static const int kNumPristineBands = 2;
static const float kMinimumPacketRatio = 0.9f;

static const int kMaxFrameBytes = 64 * 1024 * 1024;

static void PyroWaveLogMessage(void *userdata, const char *msg) {
    Log(LOG_I, @"[PyroWave] %s", msg);
}

#pragma mark - Device

// Owns the pyrowave device. Decode completion handlers keep it alive to read
// GPU timings, so it can outlive the decoder object by a frame.
@interface PyroWaveDeviceBox : NSObject
@property (nonatomic, readonly) pyrowave_device handle;
- (nullable instancetype)initWithMetalDevice:(id<MTLDevice>)device;
// GPU time in milliseconds of the decodes completed since the last call: the
// dequant and iDWT passes are reported separately (averaged per pass if more
// than one decode completed) and added together. 0 if nothing was measured.
- (double)takeGpuDecodeMs;
@end

@implementation PyroWaveDeviceBox

- (instancetype)initWithMetalDevice:(id<MTLDevice>)device {
    self = [super init];
    if (self) {
        pyrowave_device_create_info info = {};
        info.mtl_device = (__bridge void *)device;
        info.message_callback = PyroWaveLogMessage;
        pyrowave_result result = pyrowave_device_create(&info, &_handle);
        if (result != PYROWAVE_SUCCESS) {
            Log(LOG_E, @"[PyroWave] device creation failed: %s", pyrowave_result_to_string(result));
            _handle = NULL;
            return nil;
        }

        // Timing collection is off until the stats are first asked for
        [self takeGpuDecodeMs];
    }
    return self;
}

- (void)dealloc {
    if (_handle) {
        pyrowave_device_destroy(_handle);
    }
}

- (double)takeGpuDecodeMs {
    double elapsed = 0.0;
    pyrowave_device_report_performance_stats(_handle, [](void *userdata, double val) {
        *static_cast<double *>(userdata) += val;
    }, &elapsed, true);
    return elapsed;
}

@end

#pragma mark - Plane pool

// Sets of three plane textures, allocated on demand up to a fixed capacity.
@interface PyroWavePlanePool : NSObject
- (instancetype)initWithDevice:(id<MTLDevice>)device
                   pixelFormat:(MTLPixelFormat)pixelFormat
                         width:(int)width
                        height:(int)height
                     chroma444:(BOOL)chroma444;
// nil when every set is in flight, or allocation failed
- (nullable NSArray<id<MTLTexture>> *)acquire;
- (void)recycle:(NSArray<id<MTLTexture>> *)planes;
@end

@implementation PyroWavePlanePool {
    id<MTLDevice> _device;
    MTLPixelFormat _pixelFormat;
    int _width;
    int _height;
    BOOL _chroma444;
    NSLock *_lock;
    NSMutableArray<NSArray<id<MTLTexture>> *> *_free;
    NSUInteger _allocated;
}

- (instancetype)initWithDevice:(id<MTLDevice>)device
                   pixelFormat:(MTLPixelFormat)pixelFormat
                         width:(int)width
                        height:(int)height
                     chroma444:(BOOL)chroma444 {
    self = [super init];
    if (self) {
        _device = device;
        _pixelFormat = pixelFormat;
        _width = width;
        _height = height;
        _chroma444 = chroma444;
        _lock = [[NSLock alloc] init];
        _free = [[NSMutableArray alloc] init];
    }
    return self;
}

- (NSArray<id<MTLTexture>> *)allocateSet {
    NSMutableArray<id<MTLTexture>> *planes = [[NSMutableArray alloc] initWithCapacity:3];
    for (int i = 0; i < 3; i++) {
        BOOL subsampled = (i != 0 && !_chroma444);
        MTLTextureDescriptor *desc =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:_pixelFormat
                                                               width:subsampled ? _width / 2 : _width
                                                              height:subsampled ? _height / 2 : _height
                                                           mipmapped:NO];
        desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        desc.storageMode = MTLStorageModePrivate;

        id<MTLTexture> texture = [_device newTextureWithDescriptor:desc];
        if (!texture) {
            return nil;
        }
        texture.label = [NSString stringWithFormat:@"PyroWave plane %d", i];
        [planes addObject:texture];
    }
    return planes;
}

- (NSArray<id<MTLTexture>> *)acquire {
    NSArray<id<MTLTexture>> *planes = nil;

    [_lock lock];
    if (_free.count > 0) {
        planes = _free.lastObject;
        [_free removeLastObject];
    }
    else if (_allocated < kPoolCapacity) {
        planes = [self allocateSet];
        if (planes) {
            _allocated++;
        }
    }
    [_lock unlock];

    return planes;
}

- (void)recycle:(NSArray<id<MTLTexture>> *)planes {
    [_lock lock];
    [_free addObject:planes];
    [_lock unlock];
}

@end

#pragma mark - Decoder

@implementation PyroWaveDecoder {
    id<MTLDevice> _mtlDevice;
    id<MTLCommandQueue> _commandQueue;
    id<MTLCommandBuffer> _lastCommandBuffer;
    PyroWavePlanePool *_pool;

    PyroWaveDeviceBox *_pwDevice;
    pyrowave_decoder _pwDecoder;

    // Per-frame parse state, kept to reuse allocations
    PyroWave::BlockLayout _layout;
    std::vector<uint32_t> _bitstream;
    std::vector<PyroWaveFraming::Segment> _segments;
    PyroWaveFraming::Frame _parsed;
}

+ (BOOL)isSupported {
    static BOOL supported;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        supported = device != nil && pyrowave_device_is_supported((__bridge void *)device);
    });
    return supported;
}

- (instancetype)initWithVideoFormat:(int)videoFormat width:(int)width height:(int)height {
    self = [super init];
    if (!self) {
        return nil;
    }

    _width = width;
    _height = height;
    _tenBit = (videoFormat & VIDEO_FORMAT_MASK_10BIT) != 0;
    _chroma444 = (videoFormat & VIDEO_FORMAT_MASK_YUV444) != 0;

    if (!_chroma444 && ((width | height) & 1)) {
        Log(LOG_E, @"[PyroWave] 4:2:0 needs even dimensions, got %dx%d", width, height);
        return nil;
    }

    if (!_layout.init(width, height, _chroma444 ? PyroWave::ChromaSubsampling::Chroma444
                                                : PyroWave::ChromaSubsampling::Chroma420)) {
        Log(LOG_E, @"[PyroWave] %dx%d cannot be represented in the bitstream", width, height);
        return nil;
    }

    // The renderer also uses the system default device, so the planes can be
    // sampled by it directly.
    _mtlDevice = MTLCreateSystemDefaultDevice();
    if (!_mtlDevice) {
        Log(LOG_E, @"[PyroWave] Metal isn't supported on this device");
        return nil;
    }

    _pwDevice = [[PyroWaveDeviceBox alloc] initWithMetalDevice:_mtlDevice];
    if (!_pwDevice) {
        return nil;
    }

    pyrowave_decoder_create_info decoderInfo = {};
    decoderInfo.device = _pwDevice.handle;
    decoderInfo.width = width;
    decoderInfo.height = height;
    decoderInfo.chroma = _chroma444 ? PYROWAVE_CHROMA_SUBSAMPLING_444 : PYROWAVE_CHROMA_SUBSAMPLING_420;
    pyrowave_result result = pyrowave_decoder_create(&decoderInfo, &_pwDecoder);
    if (result != PYROWAVE_SUCCESS) {
        Log(LOG_E, @"[PyroWave] decoder creation failed: %s", pyrowave_result_to_string(result));
        _pwDecoder = NULL;
        return nil;
    }

    _commandQueue = [_mtlDevice newCommandQueue];
    _commandQueue.label = @"PyroWave decode";

    // The decoder writes normalized values, so the plane format only sets the
    // precision that is kept.
    _pool = [[PyroWavePlanePool alloc] initWithDevice:_mtlDevice
                                          pixelFormat:_tenBit ? MTLPixelFormatR16Unorm : MTLPixelFormatR8Unorm
                                                width:width
                                               height:height
                                            chroma444:_chroma444];

    // Exercise the whole decode path once before the stream starts, so a
    // failure shows here rather than as a black stream.
    if (![self decodeTestFrame]) {
        Log(LOG_E, @"[PyroWave] test frame decode failed");
        return nil;
    }

    Log(LOG_I, @"[PyroWave] init %dx%d %@ %@, format 0x%04x", width, height,
        _chroma444 ? @"4:4:4" : @"4:2:0", _tenBit ? @"10-bit" : @"8-bit", videoFormat);
    return self;
}

- (void)dealloc {
    // Let the GPU finish before the decoder's resources go away
    [_lastCommandBuffer waitUntilCompleted];
    _lastCommandBuffer = nil;

    // The device goes when the last completion handler lets go of it
    if (_pwDecoder) {
        pyrowave_decoder_destroy(_pwDecoder);
    }
}

- (BOOL)isReadyAllowingPartial:(BOOL)partial {
    return pyrowave_decoder_decode_is_ready_with_sideband(_pwDecoder, partial, kNumPristineBands,
                                                          kMinimumPacketRatio, NULL, 0);
}

// Encodes the decode of the pushed packets into a new command buffer
- (id<MTLCommandBuffer>)encodeDecodeInto:(NSArray<id<MTLTexture>> *)planes {
    id<MTLCommandBuffer> commandBuffer = [_commandQueue commandBuffer];
    if (!commandBuffer) {
        return nil;
    }
    commandBuffer.label = @"PyroWave decode";

    pyrowave_gpu_buffers buffers = {};
    for (int i = 0; i < 3; i++) {
        buffers.planes[i] = (__bridge void *)planes[i];
    }

    pyrowave_result result =
        pyrowave_decoder_decode_gpu_buffer(_pwDecoder, (__bridge void *)commandBuffer, &buffers);
    if (result != PYROWAVE_SUCCESS) {
        Log(LOG_E, @"[PyroWave] decode failed: %s", pyrowave_result_to_string(result));
        return nil;
    }
    return commandBuffer;
}

// A complete frame with no active wavelet blocks decodes to neutral gray.
- (BOOL)decodeTestFrame {
    PyroWave::BitstreamSequenceHeader testFrame = {};
    testFrame.width_minus_1 = _width - 1;
    testFrame.height_minus_1 = _height - 1;
    testFrame.extended = 1;
    testFrame.code = PyroWave::BITSTREAM_EXTENDED_CODE_START_OF_FRAME;
    testFrame.chroma_resolution = _chroma444 ? PyroWave::CHROMA_RESOLUTION_444 : PyroWave::CHROMA_RESOLUTION_420;

    NSArray<id<MTLTexture>> *planes = [_pool acquire];
    if (!planes) {
        return NO;
    }

    BOOL ok = pyrowave_decoder_push_packet(_pwDecoder, &testFrame, sizeof(testFrame)) == PYROWAVE_SUCCESS &&
              [self isReadyAllowingPartial:NO];
    if (ok) {
        id<MTLCommandBuffer> commandBuffer = [self encodeDecodeInto:planes];
        if (commandBuffer) {
            [commandBuffer commit];
            [commandBuffer waitUntilCompleted];
            ok = commandBuffer.status == MTLCommandBufferStatusCompleted;
            if (!ok) {
                Log(LOG_E, @"[PyroWave] test frame command buffer failed: %@", commandBuffer.error);
            }
        }
        else {
            ok = NO;
        }
    }

    pyrowave_decoder_clear(_pwDecoder);
    [_pool recycle:planes];

    // The test frame's timing includes pipeline warm-up; keep it out of the stats
    [_pwDevice takeGpuDecodeMs];
    return ok;
}

// Copies the decode unit into _bitstream and records which byte range each RTP
// packet carried, whether it was lost (zero-filled), and whether the host
// flagged it as starting with a record. RTP fragments may split PyroWave
// records, so the whole decode unit is parsed at once.
- (BOOL)assembleDecodeUnit:(PDECODE_UNIT)decodeUnit {
    if (decodeUnit->fullLength < 8 || decodeUnit->fullLength > kMaxFrameBytes ||
        decodeUnit->fullLength % sizeof(uint32_t) != 0) {
        return NO;
    }

    size_t length = 0;
    for (PLENTRY entry = decodeUnit->bufferList; entry != NULL; entry = entry->next) {
        if (!entry->data || entry->length <= 0 ||
            size_t(entry->length) > size_t(decodeUnit->fullLength) - length) {
            return NO;
        }
        length += entry->length;
    }
    if (length != size_t(decodeUnit->fullLength)) {
        return NO;
    }

    _bitstream.resize(length / sizeof(uint32_t));
    _segments.clear();
    uint8_t *output = reinterpret_cast<uint8_t *>(_bitstream.data());
    size_t offset = 0;
    for (PLENTRY entry = decodeUnit->bufferList; entry != NULL; entry = entry->next) {
        _segments.push_back({ offset, size_t(entry->length), entry->bufferType == BUFFER_TYPE_LOST,
                              entry->bufferType == BUFFER_TYPE_RECORD_START });
        memcpy(output + offset, entry->data, entry->length);
        offset += entry->length;
    }
    return YES;
}

- (BOOL)dropFrame:(int)frameNumber reason:(const char *)reason {
    Log(LOG_W, @"[PyroWave] dropping frame %d: %s", frameNumber, reason);
    pyrowave_decoder_clear(_pwDecoder);
    return NO;
}

- (BOOL)decodeUnit:(PDECODE_UNIT)decodeUnit completion:(PyroWaveFrameHandler)completion {
    const int frameNumber = decodeUnit->frameNumber;

    if (decodeUnit->hdrActive && !_tenBit) {
        return [self dropFrame:frameNumber reason:"HDR frame received on an 8-bit stream"];
    }
    if (![self assembleDecodeUnit:decodeUnit]) {
        return [self dropFrame:frameNumber reason:"invalid frame framing"];
    }

    const uint8_t *data = reinterpret_cast<const uint8_t *>(_bitstream.data());
    std::string parseError;
    if (!PyroWaveFraming::parse(data, _bitstream.size() * sizeof(uint32_t), _segments,
                                decodeUnit->pyrowaveCriticalPackets, _layout, _parsed, parseError)) {
        return [self dropFrame:frameNumber reason:parseError.c_str()];
    }
    if (_parsed.partial && !_parsed.coarseLevelIntact) {
        return [self dropFrame:frameNumber reason:"part of the coarsest wavelet level was lost"];
    }

    // Each decode unit is an independent frame. Reset the decoder's three-bit
    // sequence tracker so network gaps cannot make a newer frame look like an
    // old packet.
    pyrowave_decoder_clear(_pwDecoder);
    for (const auto &span : _parsed.spans) {
        if (pyrowave_decoder_push_packet(_pwDecoder, data + span.offset, span.size) != PYROWAVE_SUCCESS) {
            return [self dropFrame:frameNumber reason:"codec rejected a record"];
        }
    }

    if (![self isReadyAllowingPartial:_parsed.partial]) {
        return [self dropFrame:frameNumber reason:"corrupt or incomplete bitstream"];
    }

    NSArray<id<MTLTexture>> *planes = [_pool acquire];
    if (!planes) {
        // Every plane set is in flight (the renderer is far behind)
        return [self dropFrame:frameNumber reason:"frame pool exhausted"];
    }

    id<MTLCommandBuffer> commandBuffer = [self encodeDecodeInto:planes];
    if (!commandBuffer) {
        [_pool recycle:planes];
        return [self dropFrame:frameNumber reason:"GPU decode submission failed"];
    }

    // The planes are handed on only once the GPU has written them, since the
    // renderer samples them from a different command queue.
    // pyrowave resolves this decode's pass timestamps in a completion handler it
    // registered while encoding, which runs before this one.
    PyroWavePlanePool *pool = _pool;
    PyroWaveDeviceBox *device = _pwDevice;
    [commandBuffer addCompletedHandler:^(id<MTLCommandBuffer> cb) {
        double gpuDecodeMs = [device takeGpuDecodeMs];
        if (cb.status != MTLCommandBufferStatusCompleted) {
            Log(LOG_E, @"[PyroWave] frame %d: decode command buffer failed: %@", frameNumber, cb.error);
            [pool recycle:planes];
            return;
        }
        completion(planes, ^{
            [pool recycle:planes];
        }, gpuDecodeMs);
    }];
    [commandBuffer commit];
    _lastCommandBuffer = commandBuffer;

    return YES;
}

@end
