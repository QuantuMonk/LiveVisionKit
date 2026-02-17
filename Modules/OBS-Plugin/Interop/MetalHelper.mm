//    *************************** LiveVisionKit ****************************
//    Copyright (C) 2022  Sebastian Di Marco (crowsinc.dev@gmail.com)
//
//    This program is free software: you can redistribute it and/or modify
//    it under the terms of the GNU General Public License as published by
//    the Free Software Foundation, either version 3 of the License, or
//    (at your option) any later version.
//
//    This program is distributed in the hope that it will be useful,
//    but WITHOUT ANY WARRANTY; without even the implied warranty of
//    MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
//    GNU General Public License for more details.
//
//    You should have received a copy of the GNU General Public License
//    along with this program.  If not, see <https://www.gnu.org/licenses/>.
// 	  **********************************************************************

#include "MetalHelper.hpp"

#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <opencv2/imgproc.hpp>

namespace lvk::metal
{

//---------------------------------------------------------------------------------------------------------------------

    static id<MTLDevice> s_Device = nil;
    static id<MTLCommandQueue> s_CommandQueue = nil;
    static id<MTLBuffer> s_SharedBuffer = nil;
    static size_t s_SharedBufferSize = 0;

//---------------------------------------------------------------------------------------------------------------------

    static void ensure_buffer(size_t required_size)
    {
        if(s_SharedBuffer == nil || s_SharedBufferSize < required_size)
        {
            s_SharedBuffer = nil;
            s_SharedBuffer = [s_Device newBufferWithLength:required_size
                                                  options:MTLResourceStorageModeShared];
            s_SharedBufferSize = required_size;
        }
    }

//---------------------------------------------------------------------------------------------------------------------

    bool Initialize(void* mtl_device)
    {
        if(mtl_device == nullptr)
            return false;

        s_Device = (__bridge id<MTLDevice>)mtl_device;
        s_CommandQueue = [s_Device newCommandQueue];

        return s_CommandQueue != nil;
    }

//---------------------------------------------------------------------------------------------------------------------

    void Release()
    {
        s_SharedBuffer = nil;
        s_SharedBufferSize = 0;
        s_CommandQueue = nil;
        s_Device = nil;
    }

//---------------------------------------------------------------------------------------------------------------------

    bool Available()
    {
        return s_Device != nil && s_CommandQueue != nil;
    }

//---------------------------------------------------------------------------------------------------------------------

    void ImportTexture(void* mtl_texture, cv::Mat& dst)
    {
        id<MTLTexture> texture = (__bridge id<MTLTexture>)mtl_texture;

        const int width = static_cast<int>(texture.width);
        const int height = static_cast<int>(texture.height);
        const size_t bytes_per_row = width * 4;
        const size_t buffer_size = bytes_per_row * height;

        ensure_buffer(buffer_size);

        // Use blit encoder to copy texture data into shared buffer
        id<MTLCommandBuffer> commandBuffer = [s_CommandQueue commandBuffer];
        id<MTLBlitCommandEncoder> blitEncoder = [commandBuffer blitCommandEncoder];

        [blitEncoder copyFromTexture:texture
                         sourceSlice:0
                         sourceLevel:0
                        sourceOrigin:MTLOriginMake(0, 0, 0)
                          sourceSize:MTLSizeMake(width, height, 1)
                            toBuffer:s_SharedBuffer
                   destinationOffset:0
              destinationBytesPerRow:bytes_per_row
            destinationBytesPerImage:buffer_size];

        [blitEncoder endEncoding];
        [commandBuffer commit];
        [commandBuffer waitUntilCompleted];

        // Wrap the shared buffer contents as a cv::Mat (zero-copy on unified memory)
        cv::Mat wrapped(height, width, CV_8UC4, s_SharedBuffer.contents);
        wrapped.copyTo(dst);
    }

//---------------------------------------------------------------------------------------------------------------------

    void ExportTexture(const cv::Mat& src, void* mtl_texture)
    {
        id<MTLTexture> texture = (__bridge id<MTLTexture>)mtl_texture;

        const int width = static_cast<int>(texture.width);
        const int height = static_cast<int>(texture.height);
        const size_t bytes_per_row = width * 4;
        const size_t buffer_size = bytes_per_row * height;

        ensure_buffer(buffer_size);

        // Copy Mat data into the shared buffer
        memcpy(s_SharedBuffer.contents, src.data, buffer_size);

        // Use blit encoder to copy shared buffer into texture
        id<MTLCommandBuffer> commandBuffer = [s_CommandQueue commandBuffer];
        id<MTLBlitCommandEncoder> blitEncoder = [commandBuffer blitCommandEncoder];

        [blitEncoder copyFromBuffer:s_SharedBuffer
                       sourceOffset:0
                  sourceBytesPerRow:bytes_per_row
                sourceBytesPerImage:buffer_size
                         sourceSize:MTLSizeMake(width, height, 1)
                          toTexture:texture
                   destinationSlice:0
                   destinationLevel:0
                  destinationOrigin:MTLOriginMake(0, 0, 0)];

        [blitEncoder endEncoding];
        [commandBuffer commit];
        [commandBuffer waitUntilCompleted];
    }

//---------------------------------------------------------------------------------------------------------------------
// Metal Perspective Warp
//---------------------------------------------------------------------------------------------------------------------

    static NSString* const kWarpShaderSource = @R"(
        #include <metal_stdlib>
        using namespace metal;

        struct WarpParams {
            float h0, h1, h2;  // Homography row 0
            float h3, h4, h5;  // Homography row 1
            float h6, h7, h8;  // Homography row 2
            int width;
            int height;
            int srcStep;
            int dstStep;
            uchar bgVal;
        };

        kernel void perspectiveWarp(
            device const uchar* src [[buffer(0)]],
            device uchar* dst       [[buffer(1)]],
            constant WarpParams& p  [[buffer(2)]],
            uint2 gid [[thread_position_in_grid]])
        {
            if ((int)gid.x >= p.width || (int)gid.y >= p.height) return;

            float fx = float(gid.x);
            float fy = float(gid.y);

            // Apply inverse homography: dst coord -> src coord
            float denom = p.h6 * fx + p.h7 * fy + p.h8;
            float sx = (p.h0 * fx + p.h1 * fy + p.h2) / denom;
            float sy = (p.h3 * fx + p.h4 * fy + p.h5) / denom;

            int x0 = int(floor(sx));
            int y0 = int(floor(sy));

            // Border check: use background if bilinear window is out of bounds
            if (x0 < 0 || y0 < 0 || x0 + 1 >= p.width || y0 + 1 >= p.height)
            {
                dst[gid.y * p.dstStep + gid.x] = p.bgVal;
                return;
            }

            // Bilinear interpolation
            float a = sx - float(x0);
            float b = sy - float(y0);

            float v00 = float(src[y0 * p.srcStep + x0]);
            float v10 = float(src[y0 * p.srcStep + x0 + 1]);
            float v01 = float(src[(y0 + 1) * p.srcStep + x0]);
            float v11 = float(src[(y0 + 1) * p.srcStep + x0 + 1]);

            float v = v00 * (1.0f - a) * (1.0f - b)
                    + v10 * a * (1.0f - b)
                    + v01 * (1.0f - a) * b
                    + v11 * a * b;

            dst[gid.y * p.dstStep + gid.x] = uchar(clamp(v, 0.0f, 255.0f));
        }
    )";

    static id<MTLDevice> s_WarpDevice = nil;
    static id<MTLCommandQueue> s_WarpQueue = nil;
    static id<MTLComputePipelineState> s_WarpPipeline = nil;
    static id<MTLBuffer> s_WarpSrc = nil;
    static id<MTLBuffer> s_WarpDst = nil;
    static size_t s_WarpBufSize = 0;

//---------------------------------------------------------------------------------------------------------------------

    bool InitWarp()
    {
        s_WarpDevice = MTLCreateSystemDefaultDevice();
        if(s_WarpDevice == nil)
            return false;

        s_WarpQueue = [s_WarpDevice newCommandQueue];
        if(s_WarpQueue == nil)
            return false;

        // Compile the perspective warp shader at runtime
        NSError* error = nil;
        id<MTLLibrary> library = [s_WarpDevice newLibraryWithSource:kWarpShaderSource
                                                            options:nil
                                                              error:&error];
        if(library == nil)
            return false;

        id<MTLFunction> function = [library newFunctionWithName:@"perspectiveWarp"];
        if(function == nil)
            return false;

        s_WarpPipeline = [s_WarpDevice newComputePipelineStateWithFunction:function error:&error];
        return s_WarpPipeline != nil;
    }

//---------------------------------------------------------------------------------------------------------------------

    void ReleaseWarp()
    {
        s_WarpSrc = nil;
        s_WarpDst = nil;
        s_WarpBufSize = 0;
        s_WarpPipeline = nil;
        s_WarpQueue = nil;
        s_WarpDevice = nil;
    }

//---------------------------------------------------------------------------------------------------------------------

    bool WarpAvailable()
    {
        return s_WarpPipeline != nil;
    }

//---------------------------------------------------------------------------------------------------------------------

    static void ensure_warp_buffers(size_t required)
    {
        if(s_WarpBufSize < required)
        {
            s_WarpSrc = [s_WarpDevice newBufferWithLength:required
                                                  options:MTLResourceStorageModeShared];
            s_WarpDst = [s_WarpDevice newBufferWithLength:required
                                                  options:MTLResourceStorageModeShared];
            s_WarpBufSize = required;
        }
    }

//---------------------------------------------------------------------------------------------------------------------

    bool PerspectiveWarp(
        const cv::UMat& src, cv::UMat& dst,
        const cv::Mat& homography, const cv::Scalar& background)
    {
        if(!WarpAvailable() || src.type() != CV_8UC1)
            return false;

        const int width = src.cols;
        const int height = src.rows;

        // Get CPU-accessible data (zero-copy when OpenCL is disabled)
        cv::Mat srcMat = src.getMat(cv::ACCESS_READ);
        const size_t srcSize = static_cast<size_t>(srcMat.step[0]) * height;
        const size_t dstSize = srcSize; // Same dimensions

        ensure_warp_buffers(std::max(srcSize, dstSize));

        // Copy source data to Metal shared buffer
        memcpy(s_WarpSrc.contents, srcMat.data, srcSize);

        // Pack the homography (CV_64F) into float params struct
        struct WarpParams {
            float h[9];
            int32_t width, height, srcStep, dstStep;
            uint8_t bgVal;
        };

        WarpParams params;
        const double* hdata = homography.ptr<double>();
        for(int i = 0; i < 9; i++)
            params.h[i] = static_cast<float>(hdata[i]);
        params.width = width;
        params.height = height;
        params.srcStep = static_cast<int32_t>(srcMat.step[0]);
        params.dstStep = static_cast<int32_t>(srcMat.step[0]); // Same layout
        params.bgVal = static_cast<uint8_t>(std::clamp(background[0], 0.0, 255.0));

        // Encode and dispatch
        id<MTLCommandBuffer> cmdBuf = [s_WarpQueue commandBuffer];
        id<MTLComputeCommandEncoder> encoder = [cmdBuf computeCommandEncoder];

        [encoder setComputePipelineState:s_WarpPipeline];
        [encoder setBuffer:s_WarpSrc offset:0 atIndex:0];
        [encoder setBuffer:s_WarpDst offset:0 atIndex:1];
        [encoder setBytes:&params length:sizeof(params) atIndex:2];

        // Calculate thread group sizes
        NSUInteger threadW = s_WarpPipeline.threadExecutionWidth;
        NSUInteger threadH = s_WarpPipeline.maxTotalThreadsPerThreadgroup / threadW;
        MTLSize threadGroupSize = MTLSizeMake(threadW, threadH, 1);
        MTLSize gridSize = MTLSizeMake(width, height, 1);

        [encoder dispatchThreads:gridSize threadsPerThreadgroup:threadGroupSize];
        [encoder endEncoding];
        [cmdBuf commit];
        [cmdBuf waitUntilCompleted];

        // Copy result back to destination UMat
        dst.create(height, width, CV_8UC1);
        cv::Mat dstMat = dst.getMat(cv::ACCESS_WRITE);
        memcpy(dstMat.data, s_WarpDst.contents, dstSize);

        return true;
    }

//---------------------------------------------------------------------------------------------------------------------
// Metal Feature Tracking (FAST + Pyramidal Lucas-Kanade)
//---------------------------------------------------------------------------------------------------------------------

    static NSString* const kTrackingShaderSource = @R"(
        #include <metal_stdlib>
        using namespace metal;

        // ---- FAST-9-16 Feature Detection ----

        struct FASTParams {
            int width;
            int height;
            int step;
            int threshold;
            int maxKeypoints;
        };

        struct FASTKeypoint {
            float x, y, response;
        };

        kernel void fastDetect(
            device const uchar* image   [[buffer(0)]],
            device atomic_uint* count   [[buffer(1)]],
            device FASTKeypoint* kps    [[buffer(2)]],
            constant FASTParams& params [[buffer(3)]],
            uint2 gid [[thread_position_in_grid]])
        {
            int x = (int)gid.x;
            int y = (int)gid.y;
            if (x < 3 || y < 3 || x >= params.width - 3 || y >= params.height - 3) return;

            int s = params.step;
            int cp = (int)image[y * s + x];
            int cb = cp + params.threshold;
            int cd = cp - params.threshold;

            // Read 16 circle pixels (radius 3 Bresenham circle)
            int v[16];
            v[0]  = image[(y-3)*s + x];     v[1]  = image[(y-3)*s + x+1];
            v[2]  = image[(y-2)*s + x+2];   v[3]  = image[(y-1)*s + x+3];
            v[4]  = image[y*s + x+3];       v[5]  = image[(y+1)*s + x+3];
            v[6]  = image[(y+2)*s + x+2];   v[7]  = image[(y+3)*s + x+1];
            v[8]  = image[(y+3)*s + x];     v[9]  = image[(y+3)*s + x-1];
            v[10] = image[(y+2)*s + x-2];   v[11] = image[(y+1)*s + x-3];
            v[12] = image[y*s + x-3];       v[13] = image[(y-1)*s + x-3];
            v[14] = image[(y-2)*s + x-2];   v[15] = image[(y-3)*s + x-1];

            // Quick rejection: check cardinal points (0,4,8,12)
            int nb = (v[0]>cb) + (v[4]>cb) + (v[8]>cb) + (v[12]>cb);
            int nd = (v[0]<cd) + (v[4]<cd) + (v[8]<cd) + (v[12]<cd);
            if (nb < 3 && nd < 3) return;

            // Full test: find 9 contiguous brighter or darker pixels
            bool found = false;
            float score = 0;

            if (nb >= 3) {
                int run = 0; float sc = 0;
                for (int i = 0; i < 25; i++) {
                    if (v[i%16] > cb) {
                        run++; sc += float(v[i%16] - cp);
                        if (run >= 9) { found = true; score = sc; break; }
                    } else { run = 0; sc = 0; }
                }
            }
            if (!found && nd >= 3) {
                int run = 0; float sc = 0;
                for (int i = 0; i < 25; i++) {
                    if (v[i%16] < cd) {
                        run++; sc += float(cp - v[i%16]);
                        if (run >= 9) { found = true; score = sc; break; }
                    } else { run = 0; sc = 0; }
                }
            }

            if (!found) return;

            uint idx = atomic_fetch_add_explicit(count, 1, memory_order_relaxed);
            if (idx < (uint)params.maxKeypoints) {
                kps[idx].x = float(x);
                kps[idx].y = float(y);
                kps[idx].response = score;
            }
        }

        // ---- Pyramidal Lucas-Kanade Optical Flow ----

        struct LKParams {
            int halfWinW;
            int halfWinH;
            int maxLevel;
            int maxIters;
            float epsilon;
            int numPoints;
            int pyrWidth[4];
            int pyrHeight[4];
            int pyrStep[4];
            int pyrOffset[4];
        };

        struct LKPoint { float x, y; };

        inline float lkSample(device const uchar* img, int step, int w, int h, float x, float y) {
            int x0 = (int)floor(x);
            int y0 = (int)floor(y);
            if (x0 < 0 || y0 < 0 || x0 >= w - 1 || y0 >= h - 1) return 0.0f;
            float a = x - (float)x0;
            float b = y - (float)y0;
            int i = y0 * step + x0;
            return (float)img[i] * (1-a)*(1-b) + (float)img[i+1] * a*(1-b)
                 + (float)img[i+step] * (1-a)*b + (float)img[i+step+1] * a*b;
        }

        kernel void lkOpticalFlow(
            device const uchar* prevPyr  [[buffer(0)]],
            device const uchar* nextPyr  [[buffer(1)]],
            device const LKPoint* prevPts [[buffer(2)]],
            device LKPoint* nextPts       [[buffer(3)]],
            device uchar* status          [[buffer(4)]],
            constant LKParams& p          [[buffer(5)]],
            uint gid [[thread_position_in_grid]])
        {
            if ((int)gid >= p.numPoints) return;

            float2 prevPt = float2(prevPts[gid].x, prevPts[gid].y);
            float2 nextPt = prevPt;
            bool valid = true;

            for (int level = p.maxLevel; level >= 0 && valid; level--) {
                float scale = 1.0f / float(1 << level);
                int w = p.pyrWidth[level];
                int h = p.pyrHeight[level];
                int st = p.pyrStep[level];
                int off = p.pyrOffset[level];
                device const uchar* pI = prevPyr + off;
                device const uchar* nI = nextPyr + off;

                float2 pPt = prevPt * scale;
                float2 nPt = nextPt * scale;
                int hw = p.halfWinW, hh = p.halfWinH;

                // Prev window must be in bounds (with gradient border)
                if (pPt.x - hw < 1 || pPt.y - hh < 1 ||
                    pPt.x + hw >= w - 2 || pPt.y + hh >= h - 2) {
                    valid = false; break;
                }

                // Compute gradient matrix G from prev image (once per level)
                float iA11 = 0, iA12 = 0, iA22 = 0;
                for (int wy = -hh; wy <= hh; wy++) {
                    for (int wx = -hw; wx <= hw; wx++) {
                        float px = pPt.x + (float)wx;
                        float py = pPt.y + (float)wy;
                        float Ix = lkSample(pI,st,w,h,px+1,py) - lkSample(pI,st,w,h,px-1,py);
                        float Iy = lkSample(pI,st,w,h,px,py+1) - lkSample(pI,st,w,h,px,py-1);
                        iA11 += Ix*Ix; iA12 += Ix*Iy; iA22 += Iy*Iy;
                    }
                }

                float D = iA11*iA22 - iA12*iA12;
                if (abs(D) < 1e-7f) { valid = false; break; }
                float invD = 1.0f / D;

                // Iterative refinement
                float2 prevDelta = float2(0, 0);
                for (int iter = 0; iter < p.maxIters && valid; iter++) {
                    if (nPt.x - hw < 0 || nPt.y - hh < 0 ||
                        nPt.x + hw >= w - 1 || nPt.y + hh >= h - 1) {
                        valid = false; break;
                    }

                    float b1 = 0, b2 = 0;
                    for (int wy = -hh; wy <= hh; wy++) {
                        for (int wx = -hw; wx <= hw; wx++) {
                            float px = pPt.x + (float)wx;
                            float py = pPt.y + (float)wy;
                            float Ix = lkSample(pI,st,w,h,px+1,py) - lkSample(pI,st,w,h,px-1,py);
                            float Iy = lkSample(pI,st,w,h,px,py+1) - lkSample(pI,st,w,h,px,py-1);
                            float Ip = lkSample(pI,st,w,h,px,py);
                            float In = lkSample(nI,st,w,h,nPt.x+(float)wx,nPt.y+(float)wy);
                            b1 += Ix*(In-Ip); b2 += Iy*(In-Ip);
                        }
                    }

                    float dx = (iA22*(-b1) - iA12*(-b2)) * invD;
                    float dy = (iA11*(-b2) - iA12*(-b1)) * invD;
                    nPt += float2(dx, dy);

                    if (dx*dx + dy*dy < p.epsilon) break;
                    if (abs(dx + prevDelta.x) < 0.01f && abs(dy + prevDelta.y) < 0.01f) {
                        nPt -= float2(dx, dy) * 0.5f;
                        break;
                    }
                    prevDelta = float2(dx, dy);
                }

                nextPt = nPt / scale;
            }

            nextPts[gid].x = valid ? nextPt.x : prevPt.x;
            nextPts[gid].y = valid ? nextPt.y : prevPt.y;
            status[gid] = valid ? 1 : 0;
        }
    )";

//---------------------------------------------------------------------------------------------------------------------

    static id<MTLDevice> s_TrackDevice = nil;
    static id<MTLCommandQueue> s_TrackQueue = nil;
    static id<MTLComputePipelineState> s_FastPipeline = nil;
    static id<MTLComputePipelineState> s_LKPipeline = nil;

    // FAST buffers
    static id<MTLBuffer> s_FastImageBuf = nil;
    static id<MTLBuffer> s_FastCountBuf = nil;
    static id<MTLBuffer> s_FastOutputBuf = nil;
    static size_t s_FastImageBufSize = 0;
    static constexpr int MAX_FAST_KEYPOINTS = 8192;

    // LK buffers
    static id<MTLBuffer> s_LKPrevPyrBuf = nil;
    static id<MTLBuffer> s_LKNextPyrBuf = nil;
    static id<MTLBuffer> s_LKPrevPtsBuf = nil;
    static id<MTLBuffer> s_LKNextPtsBuf = nil;
    static id<MTLBuffer> s_LKStatusBuf = nil;
    static size_t s_LKPyrBufSize = 0;
    static size_t s_LKPtsBufSize = 0;

//---------------------------------------------------------------------------------------------------------------------

    bool InitTracking()
    {
        s_TrackDevice = MTLCreateSystemDefaultDevice();
        if(s_TrackDevice == nil) return false;

        s_TrackQueue = [s_TrackDevice newCommandQueue];
        if(s_TrackQueue == nil) return false;

        NSError* error = nil;
        id<MTLLibrary> library = [s_TrackDevice newLibraryWithSource:kTrackingShaderSource
                                                             options:nil
                                                               error:&error];
        if(library == nil) {
            NSLog(@"[LVK] Metal tracking shader compile error: %@", error);
            return false;
        }

        id<MTLFunction> fastFn = [library newFunctionWithName:@"fastDetect"];
        id<MTLFunction> lkFn = [library newFunctionWithName:@"lkOpticalFlow"];
        if(fastFn == nil || lkFn == nil) return false;

        s_FastPipeline = [s_TrackDevice newComputePipelineStateWithFunction:fastFn error:&error];
        s_LKPipeline = [s_TrackDevice newComputePipelineStateWithFunction:lkFn error:&error];

        // Pre-allocate FAST output buffers (fixed size)
        s_FastCountBuf = [s_TrackDevice newBufferWithLength:sizeof(uint32_t)
                                                    options:MTLResourceStorageModeShared];
        s_FastOutputBuf = [s_TrackDevice newBufferWithLength:MAX_FAST_KEYPOINTS * 3 * sizeof(float)
                                                     options:MTLResourceStorageModeShared];

        return s_FastPipeline != nil && s_LKPipeline != nil;
    }

//---------------------------------------------------------------------------------------------------------------------

    void ReleaseTracking()
    {
        s_FastImageBuf = nil; s_FastCountBuf = nil; s_FastOutputBuf = nil;
        s_FastImageBufSize = 0;
        s_LKPrevPyrBuf = nil; s_LKNextPyrBuf = nil;
        s_LKPrevPtsBuf = nil; s_LKNextPtsBuf = nil; s_LKStatusBuf = nil;
        s_LKPyrBufSize = 0; s_LKPtsBufSize = 0;
        s_FastPipeline = nil; s_LKPipeline = nil;
        s_TrackQueue = nil; s_TrackDevice = nil;
    }

//---------------------------------------------------------------------------------------------------------------------

    bool TrackingAvailable()
    {
        return s_FastPipeline != nil && s_LKPipeline != nil;
    }

//---------------------------------------------------------------------------------------------------------------------

    void FastDetect(
        const cv::Mat& image, int threshold,
        std::vector<cv::KeyPoint>& keypoints)
    {
        if(!TrackingAvailable() || image.type() != CV_8UC1) return;

        const int w = image.cols, h = image.rows;
        const size_t imageSize = image.step[0] * h;

        // Ensure image buffer
        if(s_FastImageBufSize < imageSize)
        {
            s_FastImageBuf = [s_TrackDevice newBufferWithLength:imageSize
                                                       options:MTLResourceStorageModeShared];
            s_FastImageBufSize = imageSize;
        }

        memcpy(s_FastImageBuf.contents, image.data, imageSize);

        // Reset atomic counter
        *(uint32_t*)s_FastCountBuf.contents = 0;

        // Set params (must match shader struct layout)
        struct { int32_t width, height, step, threshold, maxKeypoints; } params;
        params.width = w;
        params.height = h;
        params.step = static_cast<int32_t>(image.step[0]);
        params.threshold = threshold;
        params.maxKeypoints = MAX_FAST_KEYPOINTS;

        // Dispatch
        id<MTLCommandBuffer> cmdBuf = [s_TrackQueue commandBuffer];
        id<MTLComputeCommandEncoder> enc = [cmdBuf computeCommandEncoder];
        [enc setComputePipelineState:s_FastPipeline];
        [enc setBuffer:s_FastImageBuf offset:0 atIndex:0];
        [enc setBuffer:s_FastCountBuf offset:0 atIndex:1];
        [enc setBuffer:s_FastOutputBuf offset:0 atIndex:2];
        [enc setBytes:&params length:sizeof(params) atIndex:3];

        NSUInteger tw = s_FastPipeline.threadExecutionWidth;
        NSUInteger th_g = s_FastPipeline.maxTotalThreadsPerThreadgroup / tw;
        [enc dispatchThreads:MTLSizeMake(w, h, 1) threadsPerThreadgroup:MTLSizeMake(tw, th_g, 1)];
        [enc endEncoding];
        [cmdBuf commit];
        [cmdBuf waitUntilCompleted];

        // Read results
        uint32_t count = std::min(*(uint32_t*)s_FastCountBuf.contents, (uint32_t)MAX_FAST_KEYPOINTS);
        struct FASTKp { float x, y, response; };
        auto* kps = (FASTKp*)s_FastOutputBuf.contents;

        keypoints.clear();
        keypoints.reserve(count);
        for(uint32_t i = 0; i < count; i++)
        {
            cv::KeyPoint kp;
            kp.pt = cv::Point2f(kps[i].x, kps[i].y);
            kp.response = kps[i].response;
            kp.size = 7.0f;
            kp.angle = -1.0f;
            kp.octave = 0;
            kp.class_id = -1;
            keypoints.push_back(kp);
        }
    }

//---------------------------------------------------------------------------------------------------------------------

    void OpticalFlowLK(
        const cv::Mat& prevImg, const cv::Mat& nextImg,
        const std::vector<cv::Point2f>& prevPts,
        std::vector<cv::Point2f>& nextPts,
        std::vector<uchar>& status,
        cv::Size winSize, int maxLevel, int maxCount, double epsilon)
    {
        if(!TrackingAvailable() || prevPts.empty())
        {
            nextPts.resize(prevPts.size());
            status.assign(prevPts.size(), 0);
            return;
        }

        // Build image pyramids on CPU (images are small ~320x180)
        std::vector<cv::Mat> prevPyr, nextPyr;
        prevPyr.push_back(prevImg.clone());
        nextPyr.push_back(nextImg.clone());
        for(int i = 1; i <= maxLevel; i++)
        {
            cv::Mat pd, nd;
            cv::pyrDown(prevPyr.back(), pd);
            cv::pyrDown(nextPyr.back(), nd);
            prevPyr.push_back(pd);
            nextPyr.push_back(nd);
        }

        // Build params struct (must match shader layout)
        struct {
            int32_t halfWinW, halfWinH;
            int32_t maxLevel, maxIters;
            float epsilon;
            int32_t numPoints;
            int32_t pyrWidth[4], pyrHeight[4], pyrStep[4], pyrOffset[4];
        } params = {};

        params.halfWinW = winSize.width / 2;
        params.halfWinH = winSize.height / 2;
        params.maxLevel = maxLevel;
        params.maxIters = maxCount;
        params.epsilon = static_cast<float>(epsilon * epsilon);
        params.numPoints = static_cast<int32_t>(prevPts.size());

        size_t totalPyrSize = 0;
        for(int i = 0; i <= maxLevel && i < 4; i++)
        {
            params.pyrWidth[i] = prevPyr[i].cols;
            params.pyrHeight[i] = prevPyr[i].rows;
            params.pyrStep[i] = static_cast<int32_t>(prevPyr[i].step[0]);
            params.pyrOffset[i] = static_cast<int32_t>(totalPyrSize);
            totalPyrSize += prevPyr[i].step[0] * prevPyr[i].rows;
        }

        // Ensure pyramid buffers
        if(s_LKPyrBufSize < totalPyrSize)
        {
            s_LKPrevPyrBuf = [s_TrackDevice newBufferWithLength:totalPyrSize
                                                        options:MTLResourceStorageModeShared];
            s_LKNextPyrBuf = [s_TrackDevice newBufferWithLength:totalPyrSize
                                                        options:MTLResourceStorageModeShared];
            s_LKPyrBufSize = totalPyrSize;
        }

        // Copy pyramid data into Metal buffers
        auto* prevBuf = (uint8_t*)s_LKPrevPyrBuf.contents;
        auto* nextBuf = (uint8_t*)s_LKNextPyrBuf.contents;
        for(int i = 0; i <= maxLevel && i < 4; i++)
        {
            size_t levelSize = prevPyr[i].step[0] * prevPyr[i].rows;
            memcpy(prevBuf + params.pyrOffset[i], prevPyr[i].data, levelSize);
            memcpy(nextBuf + params.pyrOffset[i], nextPyr[i].data, levelSize);
        }

        // Ensure point/status buffers
        size_t ptsBufSize = prevPts.size() * 2 * sizeof(float);
        size_t statusBufSize = prevPts.size();
        if(s_LKPtsBufSize < ptsBufSize)
        {
            s_LKPrevPtsBuf = [s_TrackDevice newBufferWithLength:ptsBufSize
                                                        options:MTLResourceStorageModeShared];
            s_LKNextPtsBuf = [s_TrackDevice newBufferWithLength:ptsBufSize
                                                        options:MTLResourceStorageModeShared];
            s_LKStatusBuf = [s_TrackDevice newBufferWithLength:statusBufSize
                                                       options:MTLResourceStorageModeShared];
            s_LKPtsBufSize = ptsBufSize;
        }

        // Copy input points
        struct LKPoint { float x, y; };
        auto* inPts = (LKPoint*)s_LKPrevPtsBuf.contents;
        for(size_t i = 0; i < prevPts.size(); i++)
        {
            inPts[i].x = prevPts[i].x;
            inPts[i].y = prevPts[i].y;
        }

        // Dispatch LK kernel
        id<MTLCommandBuffer> cmdBuf = [s_TrackQueue commandBuffer];
        id<MTLComputeCommandEncoder> enc = [cmdBuf computeCommandEncoder];
        [enc setComputePipelineState:s_LKPipeline];
        [enc setBuffer:s_LKPrevPyrBuf offset:0 atIndex:0];
        [enc setBuffer:s_LKNextPyrBuf offset:0 atIndex:1];
        [enc setBuffer:s_LKPrevPtsBuf offset:0 atIndex:2];
        [enc setBuffer:s_LKNextPtsBuf offset:0 atIndex:3];
        [enc setBuffer:s_LKStatusBuf offset:0 atIndex:4];
        [enc setBytes:&params length:sizeof(params) atIndex:5];

        NSUInteger tw = s_LKPipeline.threadExecutionWidth;
        NSUInteger numPts = prevPts.size();
        [enc dispatchThreads:MTLSizeMake(numPts, 1, 1)
        threadsPerThreadgroup:MTLSizeMake(std::min(numPts, tw), 1, 1)];
        [enc endEncoding];
        [cmdBuf commit];
        [cmdBuf waitUntilCompleted];

        // Read results
        nextPts.resize(prevPts.size());
        status.resize(prevPts.size());
        auto* outPts = (LKPoint*)s_LKNextPtsBuf.contents;
        auto* outStatus = (uchar*)s_LKStatusBuf.contents;
        for(size_t i = 0; i < prevPts.size(); i++)
        {
            nextPts[i] = cv::Point2f(outPts[i].x, outPts[i].y);
            status[i] = outStatus[i];
        }
    }

//---------------------------------------------------------------------------------------------------------------------

}
