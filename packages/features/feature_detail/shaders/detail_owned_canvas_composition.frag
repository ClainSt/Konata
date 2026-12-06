#version 460 core
#include <flutter/runtime_effect.glsl>

// 草案只采样真实已显示的图像，坐标换算全部用实际画幅。
uniform vec2 uLensSizeDp;
uniform vec2 uTextureSizePx;
uniform vec4 uCropPx;
uniform vec4 uDestinationInLensDp;
uniform float uBandDp;
uniform float uShiftDp;
uniform float uTapInsetPx;
uniform vec3 uObsidianRgb;
uniform sampler2D uArtwork;
out vec4 fragColor;

bool inBox(vec2 p, vec2 lo, vec2 hi) {
  return all(greaterThanEqual(p, lo)) && all(lessThanEqual(p, hi));
}

vec2 sourcePx(vec2 pointDp) {
  return uCropPx.xy +
      (pointDp - uDestinationInLensDp.xy) /
          uDestinationInLensDp.zw * uCropPx.zw;
}

void main() {
  vec4 result = vec4(0.0);
  vec2 point = FlutterFragCoord().xy;
  float radius = 0.5 * uLensSizeDp.y;
  vec2 cropLo = uCropPx.xy;
  vec2 cropHi = uCropPx.xy + uCropPx.zw;
  if (uLensSizeDp.x >= uLensSizeDp.y && radius > 0.0 &&
      all(greaterThan(uTextureSizePx, vec2(2.0))) &&
      all(greaterThan(uCropPx.zw, vec2(0.0))) &&
      all(greaterThan(uDestinationInLensDp.zw, vec2(0.0))) &&
      inBox(cropLo, vec2(0.0), uTextureSizePx) &&
      inBox(cropHi, vec2(0.0), uTextureSizePx) &&
      uBandDp > 0.0 && uBandDp <= radius &&
      uShiftDp >= 0.0 && uShiftDp <= 3.0 &&
      uTapInsetPx >= 0.5 && uTapInsetPx <= 8.0 &&
      inBox(point, vec2(0.0), uLensSizeDp)) {
    vec2 q = point - 0.5 * uLensSizeDp;
    float straightHalf = 0.5 * uLensSizeDp.x - radius;
    vec2 fromSpine = vec2(q.x - clamp(q.x, -straightHalf, straightHalf), q.y);
    float distanceToSpine = length(fromSpine);
    float depth = radius - distanceToSpine;
    if (depth >= 0.0) {
      vec2 warped = point;
      if (depth < uBandDp && distanceToSpine > 0.0001) {
        float edgeWeight = 1.0 - smoothstep(0.0, uBandDp, depth);
        warped -= fromSpine / distanceToSpine * (uShiftDp * edgeWeight);
      }
      vec2 basePx = sourcePx(point);
      vec2 warpedPx = sourcePx(warped);
      vec2 texelLo = vec2(0.5);
      vec2 texelHi = uTextureSizePx - texelLo;
      vec2 lo = max(cropLo + vec2(uTapInsetPx), texelLo);
      vec2 hi = min(cropHi - vec2(uTapInsetPx), texelHi);
      if (inBox(basePx, lo, hi) && inBox(warpedPx, lo, hi)) {
        // 两道限幅只防舍入；越界分支不采样，不以夹边充当折射。
        vec2 safePx = clamp(warpedPx, lo, hi);
        vec2 uv = clamp(safePx / uTextureSizePx,
                        texelLo / uTextureSizePx, texelHi / uTextureSizePx);
        vec4 art = texture(uArtwork, uv);
        result = vec4(art.rgb + uObsidianRgb * (1.0 - art.a), 1.0);
      }
    }
  }
  // 未授权采样时保持透明，露出下面已经绘制的原按钮底板。
  fragColor = result;
}
