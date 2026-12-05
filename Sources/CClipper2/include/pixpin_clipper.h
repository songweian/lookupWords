/*
 * pixpin_clipper.h — Clipper2 的 C 接口外壳。
 *
 * 只暴露 PixPin 需要的那一件事：把检测得到的文字多边形按 Vatti 算法向外膨胀
 * （DB 后处理里的 unclip 步骤）。头文件保持纯 C，Swift 可以直接 import CClipper2。
 *
 * 上游 Clipper2 由 Angus Johnson 以 Boost Software License 1.0 发布，
 * 源码 vendored 在同目录的 clipper2/ 下，许可证见 LICENSE-Clipper2.txt。
 */

#ifndef PIXPIN_CLIPPER_H
#define PIXPIN_CLIPPER_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/** 双精度平面点。坐标系由调用方决定，这一层只做纯几何运算。 */
typedef struct PixPinPoint2D {
  double x;
  double y;
} PixPinPoint2D;

/** 拐角样式，数值与 Clipper2Lib::JoinType 一一对应。 */
typedef enum PixPinJoinType {
  PixPinJoinTypeSquare = 0,
  PixPinJoinTypeBevel = 1,
  /** DB 后处理默认用圆角外扩，和 PaddleOCR 的 pyclipper 行为一致。 */
  PixPinJoinTypeRound = 2,
  PixPinJoinTypeMiter = 3
} PixPinJoinType;

/** 错误码。0 为成功。 */
typedef enum PixPinClipperStatus {
  PixPinClipperStatusOK = 0,
  PixPinClipperStatusInvalidArgument = 1,
  /** 膨胀后没有留下任何轮廓（输入退化或 delta 过于负向）。 */
  PixPinClipperStatusEmptyResult = 2,
  PixPinClipperStatusInternalError = 3
} PixPinClipperStatus;

/**
 * 一组多边形的扁平表示。
 *
 * `points` 是所有多边形顶点首尾相接的连续缓冲区，`counts[i]` 给出第 i 个多边形
 * 的顶点数；第 i 个多边形的起点偏移等于 counts[0..<i] 之和。
 * 使用完必须调用 ::pixpin_polygon_list_free 释放。
 */
typedef struct PixPinPolygonList {
  PixPinPoint2D *points;
  size_t *counts;
  size_t polygon_count;
  size_t point_count;
} PixPinPolygonList;

/**
 * 把一个闭合多边形按 `delta` 向外（delta > 0）或向内（delta < 0）偏移。
 *
 * @param points        输入顶点，按顺序给出，不需要显式闭合（首尾点不必重复）。
 * @param count         顶点数，必须 >= 3。
 * @param delta         偏移距离，单位与输入坐标相同。DB 后处理里取
 *                      `area * unclip_ratio / perimeter`。
 * @param join_type     拐角样式，见 ::PixPinJoinType。
 * @param arc_tolerance 圆角离散误差（坐标单位）。传 0 使用 Clipper2 默认值。
 * @param miter_limit   仅在 join_type 为 Miter 时生效，传 0 使用默认值 2.0。
 * @param out           输出。成功时由本函数分配内存，调用方负责释放。
 * @return ::PixPinClipperStatusOK 表示成功。
 */
PixPinClipperStatus pixpin_offset_polygon(const PixPinPoint2D *points,
                                          size_t count,
                                          double delta,
                                          PixPinJoinType join_type,
                                          double arc_tolerance,
                                          double miter_limit,
                                          PixPinPolygonList *out);

/** 释放 ::pixpin_offset_polygon 分配的内存，并把 `list` 清零。传 NULL 是安全的。 */
void pixpin_polygon_list_free(PixPinPolygonList *list);

/** 返回 vendored Clipper2 的版本字符串，例如 "2.0.1"。用于自检与日志。 */
const char *pixpin_clipper_version(void);

#ifdef __cplusplus
}
#endif

#endif /* PIXPIN_CLIPPER_H */
