#version 460 core
#include <flutter/runtime_effect.glsl>

// 首个尺寸和采样器由引擎填充；其余几何必须来自已知的同一纹理坐标空间。
uniform vec2 uInputSize;
uniform vec2 uExpectedInputSize;
uniform vec4 uLensRectPx;
uniform float uPixelRatio;
uniform float uStrength;
uniform float uCornerRadiusPx;
uniform vec2 uHighlightDir;
uniform sampler2D uBackdrop;
out vec4 fragColor;

bool inRect(vec2 p, vec2 lo, vec2 hi) {
  return all(greaterThanEqual(p, lo)) && all(lessThanEqual(p, hi));
}

vec4 sampleBackdrop(vec2 p) {
  vec2 uv = p / uInputSize;
  // 显式 Image sampler 的坐标由当前运行时验证，不复用 BackdropFilter 翻转约定。
  return texture(uBackdrop, uv);
}

vec3 sampleFrostedInterior(vec2 center, vec2 origin, vec2 extent, vec2 texelLo, vec2 texelHi) {
  vec2 lo = max(texelLo, origin + texelLo);
  vec2 hi = min(texelHi, max(lo, origin + extent - texelLo));
  float r1 = 2.4 * uPixelRatio;
  float r2 = 5.2 * uPixelRatio;
  vec3 acc = sampleBackdrop(clamp(center, lo, hi)).rgb * 0.24;
  acc += sampleBackdrop(clamp(center + vec2(r1, 0.0), lo, hi)).rgb * 0.11;
  acc += sampleBackdrop(clamp(center + vec2(-r1, 0.0), lo, hi)).rgb * 0.11;
  acc += sampleBackdrop(clamp(center + vec2(0.0, r1), lo, hi)).rgb * 0.11;
  acc += sampleBackdrop(clamp(center + vec2(0.0, -r1), lo, hi)).rgb * 0.11;
  float d = r2 * 0.70710678;
  acc += sampleBackdrop(clamp(center + vec2(d, d), lo, hi)).rgb * 0.08;
  acc += sampleBackdrop(clamp(center + vec2(-d, d), lo, hi)).rgb * 0.08;
  acc += sampleBackdrop(clamp(center + vec2(d, -d), lo, hi)).rgb * 0.08;
  acc += sampleBackdrop(clamp(center + vec2(-d, -d), lo, hi)).rgb * 0.08;
  return acc;
}

void main() {
  vec2 p = FlutterFragCoord().xy;
  vec2 texelLo = vec2(0.5);
  vec2 texelHi = max(texelLo, uInputSize - texelLo);
  vec2 safeP = clamp(p, texelLo, texelHi);
  vec4 direct = sampleBackdrop(safeP);
  fragColor = direct;
  // 不猜测裁剪原点；尺寸不符、越界或无有效参数时保持原像素。
  vec2 origin = uLensRectPx.xy;
  vec2 extent = uLensRectPx.zw;
  if (!(any(greaterThan(abs(uInputSize - uExpectedInputSize), vec2(0.01))) ||
      any(lessThanEqual(extent, vec2(0.0))) ||
      uPixelRatio <= 0.0 || uStrength <= 0.0 || uStrength > 1.0 ||
      !inRect(origin, vec2(0.0), uInputSize) ||
      !inRect(origin + extent, vec2(0.0), uInputSize) ||
      !inRect(p, origin, origin + extent))) {
    vec2 q = p - origin - extent * 0.5;
    float maxRadius = min(extent.x, extent.y) * 0.5;
    float radius = uCornerRadiusPx > 0.0 ? min(maxRadius, uCornerRadiusPx) : maxRadius;
    vec2 axis = max(vec2(0.0), extent * 0.5 - vec2(radius));
    vec2 radial = q - clamp(q, -axis, axis);
    float distance = length(radial);
    float depth = radius - distance;
    if (depth >= 0.0) {
      float band = min(maxRadius, 14.0 * uPixelRatio);
      float frostMix = smoothstep(5.0 * uPixelRatio, 13.5 * uPixelRatio, depth);
      vec3 frostedRgb = frostMix > 0.001
          ? sampleFrostedInterior(safeP, origin, extent, texelLo, texelHi)
          : direct.rgb;

      if (distance < 0.001 || depth >= band) {
        fragColor = vec4(mix(direct.rgb, frostedRgb, frostMix), direct.a);
      } else {
        vec2 normal = radial / distance;
        float t = depth / band;
        float outerShoulder = 1.45 + 1.30 * (1.0 - smoothstep(0.0, 0.22, t));
        float innerShoulder = 1.0 - smoothstep(0.55, 1.0, t);
        float shift = min(
          3.0 * uPixelRatio,
          outerShoulder * innerShoulder * uPixelRatio * uStrength
        );
        vec2 bent = p - normal * shift;
        if (inRect(bent, texelLo, texelHi) && inRect(bent, origin, origin + extent)) {
          float rim = 1.0 - smoothstep(0.0, band, depth);
          float chroma = 0.55 * rim * (1.0 - frostMix) * uPixelRatio;
          vec2 lo = max(texelLo, origin + texelLo);
          vec2 hi = min(texelHi, max(lo, origin + extent - texelLo));
          vec4 baseSample = sampleBackdrop(bent);
          float redCh = sampleBackdrop(clamp(bent - normal * chroma, lo, hi)).r;
          float blueCh = sampleBackdrop(clamp(bent + normal * chroma, lo, hi)).b;
          vec3 lensRgb = vec3(redCh, baseSample.g, blueCh);
          vec3 mixedRgb = mix(lensRgb, frostedRgb, frostMix);

          float contrast = abs(
            dot(baseSample.rgb - direct.rgb, vec3(0.2126, 0.7152, 0.0722))
          );
          float dirLen = length(uHighlightDir);
          vec2 lightDir = dirLen > 0.001 ? uHighlightDir / dirLen : vec2(-0.45, -0.893);
          float incidence = dot(normal, lightDir);
          float edgeThin = 1.0 - smoothstep(0.0, 2.8 * uPixelRatio, depth);
          float directRim = pow(max(0.0, incidence * 0.65 + 0.35), 1.8) * edgeThin;
          float bounceRim = pow(max(0.0, -incidence * 0.70 + 0.30), 2.2) * 0.42 * edgeThin;
          float hairline = (1.0 - smoothstep(0.0, 1.35 * uPixelRatio, depth)) * 0.14;
          float spec = clamp(
            (directRim * 0.24 + bounceRim * 0.16) * (0.75 + contrast * 0.65) + hairline,
            0.0,
            0.34
          );
          float shade = max(0.0, -incidence) * edgeThin * min(0.08, contrast * 0.16 + 0.025);
          fragColor = vec4(
            mix(mixedRgb, vec3(baseSample.a), spec) * (1.0 - shade),
            baseSample.a
          );
        } else {
          fragColor = vec4(mix(direct.rgb, frostedRgb, frostMix), direct.a);
        }
      }
    }
  }
}
