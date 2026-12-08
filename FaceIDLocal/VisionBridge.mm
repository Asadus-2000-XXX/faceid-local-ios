#import "VisionBridge.h"
#import <UIKit/UIKit.h>
#include <opencv2/core.hpp>
#include <opencv2/dnn.hpp>
#include <opencv2/imgproc.hpp>
#include <opencv2/objdetect/face.hpp>
#include <algorithm>
#include <cmath>
#include <vector>

@implementation FIDFace
@end

@implementation FIDVision {
    cv::Ptr<cv::FaceDetectorYN> _detail;
    cv::Ptr<cv::FaceDetectorYN> _near;
    cv::Ptr<cv::FaceRecognizerSF> _identity;
    cv::dnn::Net _pad;
}

static std::vector<cv::Mat> detect(cv::FaceDetectorYN &net, const cv::Mat &im, int edge) {
    double s=std::min(1.0,edge/double(std::max(im.cols,im.rows)));
    cv::Mat input;
    if(s<1) cv::resize(im,input,cv::Size(cvRound(im.cols*s),cvRound(im.rows*s)),0,0,cv::INTER_AREA);
    else input=im;
    net.setInputSize(input.size());
    cv::Mat rows;
    net.detect(input,rows);
    std::vector<cv::Mat> result;
    for(int i=0;i<rows.rows;++i) {
        cv::Mat row=rows.row(i).clone();
        float *r=row.ptr<float>();
        for(int k=0;k<14;++k) r[k]*=k%2?float(im.rows)/input.rows:float(im.cols)/input.cols;
        result.emplace_back(std::move(row));
    }
    return result;
}
static float overlap(const float *a,const float *b) {
    cv::Rect2f ra(a[0],a[1],a[2],a[3]),rb(b[0],b[1],b[2],b[3]);
    float shared=(ra&rb).area();
    return shared / std::max(.001f, ra.area()+rb.area()-shared);
}
static cv::Rect bounds(const float *x,cv::Size size) {
    cv::Rect r(int(std::floor(x[0])),int(std::floor(x[1])),int(std::ceil(x[2])),int(std::ceil(x[3])));
    return r&cv::Rect(0,0,size.width,size.height);
}
- (nullable instancetype)initWithDetector:(NSString *)detector recognizer:(NSString *)recognizer pad:(NSString *)pad {
    self=[super init];
    if(!self)return nil;
    try {
        _detail=cv::FaceDetectorYN::create(detector.UTF8String,"",cv::Size(320,320),.76f,.3f,400);
        _near=cv::FaceDetectorYN::create(detector.UTF8String,"",cv::Size(320,320),.78f,.3f,250);
        _identity=cv::FaceRecognizerSF::create(recognizer.UTF8String,"");
        _pad=cv::dnn::readNetFromONNX(pad.UTF8String);
        cv::setNumThreads(3);
        return self;
    } catch(const std::exception &) { return nil; }
}
- (NSArray<FIDFace *> *)analyze:(CVPixelBufferRef)image {
    OSType format=CVPixelBufferGetPixelFormatType(image);
    bool nv12=format==kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
              format==kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    if((!nv12 && format!=kCVPixelFormatType_32BGRA) ||
       CVPixelBufferLockBaseAddress(image,kCVPixelBufferLock_ReadOnly)!=kCVReturnSuccess)return @[];
    cv::Mat im;
    try {
        const double limit=1440.0;
        if(nv12) {
            cv::Mat luma((int)CVPixelBufferGetHeightOfPlane(image,0),(int)CVPixelBufferGetWidthOfPlane(image,0),CV_8UC1,
                         CVPixelBufferGetBaseAddressOfPlane(image,0),CVPixelBufferGetBytesPerRowOfPlane(image,0));
            cv::Mat chroma((int)CVPixelBufferGetHeightOfPlane(image,1),(int)CVPixelBufferGetWidthOfPlane(image,1),CV_8UC2,
                           CVPixelBufferGetBaseAddressOfPlane(image,1),CVPixelBufferGetBytesPerRowOfPlane(image,1));
            double scale=std::min(1.0,limit/std::max(luma.cols,luma.rows));
            if(scale<1) {
                const int w=std::max(2,cvRound(luma.cols*scale)/2*2);
                const int h=std::max(2,cvRound(luma.rows*scale)/2*2);
                cv::Mat y,uv;
                cv::resize(luma,y,cv::Size(w,h),0,0,cv::INTER_AREA);
                cv::resize(chroma,uv,cv::Size(w/2,h/2),0,0,cv::INTER_AREA);
                cv::cvtColorTwoPlane(y,uv,im,cv::COLOR_YUV2BGR_NV12);
            } else cv::cvtColorTwoPlane(luma,chroma,im,cv::COLOR_YUV2BGR_NV12);
        } else {
            cv::Mat src((int)CVPixelBufferGetHeight(image),(int)CVPixelBufferGetWidth(image),CV_8UC4,
                        CVPixelBufferGetBaseAddress(image),CVPixelBufferGetBytesPerRow(image));
            double scale=std::min(1.0,limit/std::max(src.cols,src.rows));
            if(scale<1) {
                cv::Mat small;
                cv::resize(src,small,cv::Size(),scale,scale,cv::INTER_AREA);
                cv::cvtColor(small,im,cv::COLOR_BGRA2BGR);
            } else cv::cvtColor(src,im,cv::COLOR_BGRA2BGR);
        }
    } catch(const std::exception &) {
        CVPixelBufferUnlockBaseAddress(image,kCVPixelBufferLock_ReadOnly);
        return @[];
    }
    CVPixelBufferUnlockBaseAddress(image,kCVPixelBufferLock_ReadOnly);
    NSMutableArray<FIDFace *> *out=[NSMutableArray array];
    try {
        auto rows=detect(*_detail,im,700);
        for(auto &row:detect(*_near,im,330)) {
            const float *r=row.ptr<float>();
            int best=-1;float score=.40f;
            for(size_t j=0;j<rows.size();++j){
                float s=overlap(r,rows[j].ptr<float>());
                if(s>score){score=s;best=int(j);}
            }
            if(best<0) rows.push_back(row);
            else if(std::max(r[2],r[3])*700.f/std::max(im.cols,im.rows)>270.f)rows[best]=row;
        }
        std::sort(rows.begin(),rows.end(),[](const cv::Mat &a,const cv::Mat &b){
            auto x=a.ptr<float>();auto y=b.ptr<float>();return x[2]*x[3]*x[14] > y[2]*y[3]*y[14];
        });
        for(const auto &row:rows) {
            if(out.count>=5) break;
            auto r=row.ptr<float>();
            auto b=bounds(r,im.size());
            if(b.width<20 || b.height<20)continue;
            FIDFace *face=[FIDFace new];
            face.bounds=CGRectMake(float(b.x)/im.cols,float(b.y)/im.rows,float(b.width)/im.cols,float(b.height)/im.rows);
            NSMutableArray<NSValue *> *points=[NSMutableArray arrayWithCapacity:5];
            for(int i=0;i<5;++i)
                [points addObject:[NSValue valueWithCGPoint:CGPointMake(r[4+2*i]/im.cols,r[5+2*i]/im.rows)]];
            face.landmarks=points;
            face.liveness=-1;
            const float eyeX=(r[4]+r[6])*.5f,eyeY=(r[5]+r[7])*.5f;
            face.yaw=(r[8]-eyeX)/std::max(1.f,std::abs(r[4]-r[6]));
            face.pitch=(r[9]-eyeY)/std::max(1.f,r[1]+r[3]-eyeY);
            if(b.width>=48 && b.height>=48) {
                cv::Mat patch,grey,edges;
                cv::resize(im(b),patch,cv::Size(128,128),0,0,cv::INTER_LINEAR);
                cv::cvtColor(patch,grey,cv::COLOR_BGR2GRAY);
                cv::Laplacian(grey,edges,CV_32F);
                cv::Scalar mean,stddev;
                cv::meanStdDev(edges,mean,stddev);
                double light=cv::mean(grey)[0];
                if(light>22 && light<239 && stddev[0]*stddev[0]>15) {
                    cv::Mat aligned,feature;
                    _identity->alignCrop(im,row,aligned);
                    _identity->feature(aligned,feature);
                    if(feature.total()==128 && cv::norm(feature)>1.e-8) {
                        cv::normalize(feature,feature);
                        face.embedding=[NSData dataWithBytes:feature.ptr<float>() length:128*sizeof(float)];
                    }
                    cv::dnn::Image2BlobParams params(
                        cv::Scalar(1.f/63.0105f,1.f/56.4570f,1.f/55.0035f),cv::Size(128,128),
                        cv::Scalar(151.2405,119.5950,107.8395),true,CV_32F);
                    _pad.setInput(cv::dnn::blobFromImageWithParams(patch,params));
                    cv::Mat output=_pad.forward();
                    if(output.total()==2) {
                        float v=output.ptr<float>()[0];
                        if(std::isfinite(v) && v>=0 && v<=1)face.liveness=v;
                    }
                }
            }
            [out addObject:face];
        }
    } catch(const std::exception &) {}
    return out;
}
@end
