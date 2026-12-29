# 硬传图标

定稿采用[原始方案图](brand-options.png)左下角的 C 方案。蓝青色折带表示文件从一台设备交接到另一台设备。方案图由内置 `image_gen` 生成，下面保留完整提示词。

在 Windows 上运行 `./tool/brand.ps1` 即可重新导出。脚本从原图左上角起算，在像素坐标 (75, 646) 截取 532 × 532 的正方形，沿白色底板的圆角去除外侧背景和投影。[原尺寸图标](../assets/brand/yingchuan-ribbon.png)保持折带的原始像素及比例。

- Flutter 使用 `assets/brand/syncdesk.png`，桌面资源使用 `desktop/icon.png`。
- Android 的 `mipmap-*/ic_launcher.png` 分别为 48、72、96、144、192 像素。
- Windows 使用 `windows/runner/resources/app_icon.ico`，内含 16 至 256 像素的十档图像。

## 方案图提示词

```text
Use case: logo-brand.
Deliverable: a single beautiful square visual comparison board, a senior brand designer's contact sheet for an original cross-device file sharing app. Its Chinese name is pronounced Ying Chuan and evokes a solid physical connection, rapid motion and a seamless handoff. Do not write that name anywhere. Show precisely four strikingly different original app icons on a perfectly aligned two-by-two grid. Each has the same generous optical weight, frontal orientation and a modern rounded square silhouette with smooth continuous corners. Use a uniform pale cool grey backdrop, no dividing lines. The four tiles occupy 39% of the canvas width each, centered at quarter points, with crisp edges and very subtle ambient shadows. No typography, letters, numbers, labels, captions, mockups, extra decorative elements or annotations. The four ideas must have DIFFERENT silhouettes, materials and backgrounds while sharing a saturated premium blue identity. Aim for high-end industrial and digital design, polished and original, recognisable at 16px. Distinct concepts by position:
Upper left: Bold graphic reduction, immaculate ivory rounded square with a single, oversized ultramarine geometric monogram sculpted from two chisel-cut uprights, a sharply cut diagonal speed bridge between them. Precise diagonal slits let the ivory background show through. Thick silhouette subtly suggests a dynamic abstract H, strong angular Swiss style, solid ink, no gradients here.
Upper right: A radiant cobalt electric-blue rounded square tile with two thick white opposing interlocking U-shaped docking ports in one arresting asymmetric joined silhouette. One enters from upper left, the other from bottom right. A short cyan rectangular connector tab bridges the two white shapes through the centre. Softly rounded endpoints, iconic minimal playful hardware feeling, no complexity.
Lower left: An elegant sculptural blue folded ribbon bending through one open flowing S-shape like a transfer passing between endpoints, broad curved strokes with clean ribbon folds and one luminous cyan face, rich deep royal blue underside. Centered on a porcelain-white rounded square with ample breathing room. Smooth, engineered and tactile, extremely simple.
Lower right: A single vivid glacial blue crystalline shuttle gliding diagonally toward the upper right on a midnight-indigo rounded square. An abstract compact precision-cut prism in four broad translucent facets, offset luminous blue tail section, deep blue refraction, cyan edge light, restrained depth, strong diagonal silhouette. Avoid paper planes.
Maintain clear negative space and bold shape language. Never include conventional text glyphs, sets of opposing arrows, chat bubbles, a hard disk, server, cloud, phone, Wi-Fi waves, panels, dots, sparkles, noisy textures, fussy details, stock logos, watermark, or framing around the overall sheet. The largest visible objects must be the four icon tiles.
```
