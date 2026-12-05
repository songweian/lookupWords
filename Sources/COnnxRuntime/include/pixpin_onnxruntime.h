/*
 * pixpin_onnxruntime.h — 把 ONNX Runtime 的 C API 头文件引进 Swift。
 *
 * 设计要点：这个 target **不链接** libonnxruntime.dylib，只提供类型声明。
 * 真正的加载由 Sources/PixPin/OCR/ORTRuntime.swift 在运行时 dlopen 完成，
 * 入口只有一个导出符号 OrtGetApiBase，其余全是它返回的函数指针表。
 *
 * 这样做的好处：
 *   - 没跑 Scripts/fetch_onnxruntime.sh 也能 `swift build` / `swift test`；
 *   - .app 里 dylib 缺失时抛一个清楚的 Swift Error，而不是启动即崩。
 *
 * onnxruntime_c_api.h 等头文件来自 Microsoft，MIT 许可，见 LICENSE-onnxruntime.txt。
 * 版本：1.32.0（ORT_API_VERSION 32）。升级时整组替换，别只换一个文件。
 */

#ifndef PIXPIN_ONNXRUNTIME_H
#define PIXPIN_ONNXRUNTIME_H

#include "onnxruntime_c_api.h"

#ifdef __cplusplus
extern "C" {
#endif

/** 编译期写死的 ORT_API_VERSION，用来和运行时 dylib 协商 API 版本。 */
uint32_t pixpin_ort_header_api_version(void);

#ifdef __cplusplus
}
#endif

#endif /* PIXPIN_ONNXRUNTIME_H */
