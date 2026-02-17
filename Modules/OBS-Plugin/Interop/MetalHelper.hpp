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

#pragma once

#include <opencv2/core.hpp>
#include <vector>

namespace lvk::metal
{
    bool Initialize(void* mtl_device);

    void Release();

    bool Available();

    void ImportTexture(void* mtl_texture, cv::Mat& dst);

    void ExportTexture(const cv::Mat& src, void* mtl_texture);

    // Native Metal perspective warp (bypasses OpenCL translation layer)
    bool InitWarp();

    void ReleaseWarp();

    bool WarpAvailable();

    bool PerspectiveWarp(
        const cv::UMat& src, cv::UMat& dst,
        const cv::Mat& homography, const cv::Scalar& background
    );

    // Native Metal tracking (replaces OpenCL FAST + optical flow)
    bool InitTracking();

    void ReleaseTracking();

    bool TrackingAvailable();

    // FAST-9-16 feature detection via Metal compute.
    // image: CV_8UC1, threshold: FAST threshold, keypoints: output
    void FastDetect(
        const cv::Mat& image, int threshold,
        std::vector<cv::KeyPoint>& keypoints
    );

    // Sparse pyramidal Lucas-Kanade optical flow via Metal compute.
    void OpticalFlowLK(
        const cv::Mat& prevImg, const cv::Mat& nextImg,
        const std::vector<cv::Point2f>& prevPts,
        std::vector<cv::Point2f>& nextPts,
        std::vector<uchar>& status,
        cv::Size winSize = {11, 11},
        int maxLevel = 2,
        int maxCount = 3,
        double epsilon = 0.01
    );
}
