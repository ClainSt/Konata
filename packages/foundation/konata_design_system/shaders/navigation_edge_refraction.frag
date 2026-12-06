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
    float band = min(radius, 10.0 * uPixelRatio);
    if (!(distance < 0.001 || depth < 0.0 || depth >= band)) {
      vec2 normal = radial / distance;
      float rim = 1.0 - smoothstep(0.0, band, depth);
      // 双肩连续曲线使内缘位移更连贯，降低条纹局部压缩而保留中心过渡。
      float t = depth / band;
      float outerShoulder = 1.25 + 1.15 * (1.0 - smoothstep(0.0, 0.20, t));
      float innerShoulder = 1.0 - smoothstep(0.60, 1.0, t);
      float shift = min(3.0 * uPixelRatio, outerShoulder * innerShoulder * uPixelRatio * uStrength);
      vec2 bent = p - normal * shift;
      // 不以边缘夹取冒充有效折射。
      if (inRect(bent, texelLo, texelHi) && inRect(bent, origin, origin + extent)) {
        vec4 color = sampleBackdrop(bent);
        float contrast = abs(dot(color.rgb - direct.rgb, vec3(0.2126, 0.7152, 0.0722)));
        float dirLen = length(uHighlightDir);
        vec2 lightDir = dirLen > 0.001 ? uHighlightDir / dirLen : vec2(-0.45, -0.893);
        float incidence = dot(normal, lightDir);
        float light = max(0.0, incidence) * min(0.075, contrast * 0.24 + 0.014) * rim;
        float shade = max(0.0, -incidence) * min(0.035, contrast * 0.15) * rim;
        fragColor = vec4(mix(color.rgb, vec3(color.a), light) * (1.0 - shade), color.a);
      }
    }
  }
}
