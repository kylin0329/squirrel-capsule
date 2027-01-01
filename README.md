<p align="center">
  <img src="media/preview-capsule.png" alt="Squirrel 胶囊皮肤" width="720">
</p>

<h1 align="center">鼠须管 · 胶囊皮肤版（Squirrel Capsule）</h1>

<p align="center">
  <a href="https://github.com/kylin0329/squirrel-capsule/releases/latest"><img src="https://img.shields.io/github/v/release/kylin0329/squirrel-capsule?label=release" alt="release"></a>
  <a href="https://github.com/rime/squirrel"><img src="https://img.shields.io/badge/upstream-rime%2Fsquirrel%201.1.2-blue" alt="upstream 1.1.2"></a>
  <img src="https://img.shields.io/badge/platform-macOS%20arm64-lightgrey" alt="macOS arm64">
  <a href="LICENSE.txt"><img src="https://img.shields.io/badge/license-GPL--3.0-green" alt="GPL-3.0"></a>
</p>

基于 [rime/squirrel](https://github.com/rime/squirrel) 1.1.2 的定制分支：把候选条做成苹果风格的**胶囊**，按 `↓` 可展开成**候选网格**，展开与收起都是一镜到底的窗口动画。

<p align="center">
  <img src="media/demo.gif" alt="展开、翻页、收起的完整演示" width="720">
</p>

<p align="center"><sub>完整演示（18s，原速视频：<a href="media/demo.mp4">media/demo.mp4</a>）</sub></p>

## 效果

<table>
  <tr>
    <td align="center"><img src="media/grid-small.png" alt="展开的候选网格" width="420"></td>
    <td align="center"><img src="media/grid-wide.png" alt="翻到后面的宽网格" width="560"></td>
  </tr>
  <tr>
    <td align="center"><sub>按 ↓ 展开：胶囊行下方接出候选网格</sub></td>
    <td align="center"><sub>翻到后面的候选：面板随内容自然变宽</sub></td>
  </tr>
</table>

## 特性

- **胶囊皮肤**：候选条是一整条胶囊，高亮块是圆角胶囊；配色、间距、内边距全部由配置控制。
- **同心圆角**：面板圆角半径 = 高亮块半高 + 高亮块到面板边缘的间距（固定 14pt），四个角与高亮块同心，且不随选中项移动而变化。
- **下拉展开 / 收起**：按 `↓` 展开网格，`↑` 或 `Esc` 收起。窗口高度连续插值（0.26s easeOutCubic），内容顶部钉在窗口顶边逐行露出或裁掉，动画全程底角圆角可见、无位移抖动。
- **网格导航**：`←/→` 逐格移动，`↓` 下移一行（到底翻页，最后一页停住），`↑` 上移一行、到网格首行时收起重回胶囊行，高亮位置保持。
- **每候选自然宽度**：不再强制统一列宽，长词不会把整个面板撑开。
- **液态玻璃**：沿用系统 `NSGlassEffectView`，面板圆角与绘制路径同步。

## 安装

从 [Releases](https://github.com/kylin0329/squirrel-capsule/releases/latest) 下载安装包（**仅 Apple Silicon / arm64**，**未签名、未公证**）：

```bash
# 命令行安装（推荐，可绕过 Gatekeeper 拦截）
sudo installer -pkg Squirrel-capsule-1.1.2-arm64.pkg -target /
open "/Library/Input Methods/Squirrel.app"
"/Library/Input Methods/Squirrel.app/Contents/MacOS/Squirrel" --reload
```

也可以直接双击 pkg 安装；若被系统拦截，到 系统设置 → 隐私与安全性 点「仍要打开」。安装后到 系统设置 → 键盘 → 输入法 添加「鼠须管」。

## 皮肤配置

**必须配合胶囊皮肤配置使用**：胶囊模式由 `margin_x` / `margin_y` / `candidate_spacing` 这几个新配置键触发；不加载皮肤配置时程序会退化为上游默认外观，胶囊、网格和动画都不会出现。

下载 Release 附件里的 `squirrel.custom.capsule-v1.yaml`，放到 `~/Library/Rime/squirrel.custom.yaml`（已有配置请先备份，再合并 `patch:` 内容）：

```bash
cp squirrel.custom.capsule-v1.yaml ~/Library/Rime/squirrel.custom.yaml
"/Library/Input Methods/Squirrel.app/Contents/MacOS/Squirrel" --reload
```

皮肤自带两套配色：`macOS_Capsule_Light`（浅色，橙色高亮）与 `macOS_Capsule_Dark`（深色），跟随系统外观切换。

新增主题键：

| 键 | 含义 | 示例值 |
| --- | --- | --- |
| `margin_x` / `margin_y` | 窗口内边距，与圆角解耦 | `8` / `4` |
| `candidate_spacing` | 相邻高亮胶囊之间的净间距（pt） | `4` |
| `hilite_padding_x` | 高亮块左右各多包多少点 | `6` |
| `hilite_padding` | 高亮块上下各多包多少点 | `2` |

## 按键

| 按键 | 收起态（胶囊行） | 展开态（网格） |
| --- | --- | --- |
| `↓` | 展开网格 | 下移一行并翻页（最后一页不动） |
| `↑` | — | 上移一行；在网格首行时收起 |
| `←` / `→` | 切换高亮候选 | 逐格移动，可跨页 |
| `Esc` | 隐藏候选窗 | 收起回胶囊行，高亮保持 |
| `Enter` / `Space` | 上屏当前候选 | 同左 |

## 构建

相对上游只改了 4 个文件：

- `sources/SquirrelTheme.swift`：新增胶囊参数与配置键。
- `sources/SquirrelView.swift`：胶囊高亮与面板背景绘制、同心圆角、动画期间可见区裁剪。
- `sources/SquirrelPanel.swift`：网格排版、展开/收起状态机、窗口帧插值动画。
- `sources/SquirrelInputController.swift`：`←→↑↓` 与 `Esc` 按键拦截、候选高亮同步。

```bash
xcodebuild -project Squirrel.xcodeproj -configuration Release -scheme Squirrel \
  -derivedDataPath build ARCHS=arm64 ONLY_ACTIVE_ARCH=YES \
  CODE_SIGN_IDENTITY="-" CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM="" build
```

## 致谢与许可

- 上游项目：[rime/squirrel](https://github.com/rime/squirrel)、[Rime 中州韵输入法引擎](https://rime.im)，原 README 与致谢名单见上游仓库。
- 本仓库沿用上游 [GPL v3](LICENSE.txt) 许可。
