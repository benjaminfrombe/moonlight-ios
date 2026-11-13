//
//  PyroWaveDecoder.h
//  Moonlight
//
//  Decodes PyroWave decode units on the GPU using the Metal port of the codec
//  in third_party/pyrowave/metal.
//
//  Each decode unit is one independent frame. moonlight-common-c delivers it
//  with lost packets zero-filled and marked (BUFFER_TYPE_LOST), and
//  PyroWaveFraming::parse turns it into runs of intact bitstream records. The
//  records are decoded into three single-channel plane textures (Y, Cb, Cr)
//  taken from a small pool; the planes return to the pool through the recycle
//  block handed to the completion handler.
//

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include "Limelight.h"

NS_ASSUME_NONNULL_BEGIN

// Called on a Metal callback thread once the GPU has finished decoding.
// `recycle` must be called exactly once, when nothing reads the planes any more.
// `gpuDecodeMs` is the GPU time of the decode's dequant and iDWT passes, or 0
// if the device could not measure it.
typedef void (^PyroWaveFrameHandler)(NSArray<id<MTLTexture>> *planes, dispatch_block_t recycle, double gpuDecodeMs);

@interface PyroWaveDecoder : NSObject

@property (nonatomic, readonly) int width;
@property (nonatomic, readonly) int height;
@property (nonatomic, readonly) BOOL tenBit;
@property (nonatomic, readonly) BOOL chroma444;

// Whether this device's GPU can run the decoder (Apple7 family or later).
+ (BOOL)isSupported;

// Compiles the decode pipelines and decodes a test frame, so this is slow.
// Returns nil if the decoder cannot be used.
- (nullable instancetype)initWithVideoFormat:(int)videoFormat width:(int)width height:(int)height;

// Must always be called from the same thread. Returns NO if the frame was
// dropped, in which case the completion handler is never called. Frames are
// independent, so a dropped frame never needs an IDR request.
- (BOOL)decodeUnit:(PDECODE_UNIT)decodeUnit completion:(PyroWaveFrameHandler)completion;

@end

NS_ASSUME_NONNULL_END
