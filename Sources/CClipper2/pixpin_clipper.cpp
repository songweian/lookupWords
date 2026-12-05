// pixpin_clipper.cpp — pixpin_clipper.h 的实现，薄薄一层包住 Clipper2 的 InflatePaths。

#include "include/pixpin_clipper.h"

#include <cstdlib>
#include <cstring>
#include <new>

#include "clipper2/clipper.h"
#include "clipper2/clipper.version.h"

namespace {

// Clipper2 内部用 int64 定点数运算，PathsD 重载会按 10^precision 放大再缩回。
// 输入是像素坐标（量级 10^3～10^4），3 位小数既够用又离溢出很远。
constexpr int kDecimalPrecision = 3;

Clipper2Lib::JoinType ToJoinType(PixPinJoinType jt) {
  switch (jt) {
    case PixPinJoinTypeSquare: return Clipper2Lib::JoinType::Square;
    case PixPinJoinTypeBevel:  return Clipper2Lib::JoinType::Bevel;
    case PixPinJoinTypeMiter:  return Clipper2Lib::JoinType::Miter;
    case PixPinJoinTypeRound:
    default:                   return Clipper2Lib::JoinType::Round;
  }
}

}  // namespace

extern "C" PixPinClipperStatus pixpin_offset_polygon(const PixPinPoint2D *points,
                                                     size_t count,
                                                     double delta,
                                                     PixPinJoinType join_type,
                                                     double arc_tolerance,
                                                     double miter_limit,
                                                     PixPinPolygonList *out) {
  if (out == nullptr) return PixPinClipperStatusInvalidArgument;
  std::memset(out, 0, sizeof(*out));
  if (points == nullptr || count < 3) return PixPinClipperStatusInvalidArgument;

  try {
    Clipper2Lib::PathD subject;
    subject.reserve(count);
    for (size_t i = 0; i < count; ++i) {
      subject.push_back(Clipper2Lib::PointD(points[i].x, points[i].y));
    }

    Clipper2Lib::PathsD subjects{std::move(subject)};
    const Clipper2Lib::PathsD solution = Clipper2Lib::InflatePaths(
        subjects, delta, ToJoinType(join_type), Clipper2Lib::EndType::Polygon,
        miter_limit > 0.0 ? miter_limit : 2.0, kDecimalPrecision, arc_tolerance);

    size_t total_points = 0;
    size_t polygon_count = 0;
    for (const auto &path : solution) {
      if (path.size() < 3) continue;  // 退化轮廓直接丢掉，调用方拿不到无用数据
      polygon_count += 1;
      total_points += path.size();
    }
    if (polygon_count == 0) return PixPinClipperStatusEmptyResult;

    auto *point_buffer =
        static_cast<PixPinPoint2D *>(std::malloc(total_points * sizeof(PixPinPoint2D)));
    auto *count_buffer = static_cast<size_t *>(std::malloc(polygon_count * sizeof(size_t)));
    if (point_buffer == nullptr || count_buffer == nullptr) {
      std::free(point_buffer);
      std::free(count_buffer);
      return PixPinClipperStatusInternalError;
    }

    size_t point_index = 0;
    size_t polygon_index = 0;
    for (const auto &path : solution) {
      if (path.size() < 3) continue;
      count_buffer[polygon_index++] = path.size();
      for (const auto &p : path) {
        point_buffer[point_index].x = p.x;
        point_buffer[point_index].y = p.y;
        point_index += 1;
      }
    }

    out->points = point_buffer;
    out->counts = count_buffer;
    out->polygon_count = polygon_count;
    out->point_count = total_points;
    return PixPinClipperStatusOK;
  } catch (const std::bad_alloc &) {
    return PixPinClipperStatusInternalError;
  } catch (...) {
    // Clipper2 在坐标溢出等情况下会抛 Clipper2Exception，不让异常穿过 C 边界。
    return PixPinClipperStatusInternalError;
  }
}

extern "C" void pixpin_polygon_list_free(PixPinPolygonList *list) {
  if (list == nullptr) return;
  std::free(list->points);
  std::free(list->counts);
  std::memset(list, 0, sizeof(*list));
}

extern "C" const char *pixpin_clipper_version(void) { return CLIPPER2_VERSION; }
