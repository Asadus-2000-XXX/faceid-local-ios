#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreVideo/CoreVideo.h>

NS_ASSUME_NONNULL_BEGIN
@interface FIDFace : NSObject
@property(nonatomic, assign) CGRect bounds;
@property(nonatomic, copy) NSArray<NSValue *> *landmarks;
@property(nonatomic, copy, nullable) NSData *embedding;
@property(nonatomic, assign) float liveness;
@property(nonatomic, assign) float yaw;
@property(nonatomic, assign) float pitch;
@end

@interface FIDVision : NSObject
- (nullable instancetype)initWithDetector:(NSString *)detector
                             recognizer:(NSString *)recognizer pad:(NSString *)pad;
- (NSArray<FIDFace *> *)analyze:(CVPixelBufferRef)image;
@end
NS_ASSUME_NONNULL_END