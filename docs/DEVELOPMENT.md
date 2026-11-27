# 开发与验证

## 环境

- macOS；使用 Xcode 27.2 构建 iPhone Duo 适配，包含 iOS 27.2 SDK。
- App 最低 iOS 15.0；核心包也可在 macOS 14+ 测试。
- Swift Package Manager 依赖由 `Package.resolved` 锁定，初次解析需要网络。
- 运行脚本需 Python 3 和 `rg`（ripgrep）。

在独立仓库根目录打开 `Legado.xcodeproj`，选择 `Legado` Scheme。真机运行需要自行设置签名团队；请勿将证书或描述文件提交到仓库。

## 代码结构

| 路径 | 用途 |
| --- | --- |
| `App/` | SwiftUI 页面、UIKit 阅读器、应用入口与资源 |
| `Sources/LegadoCore/` | 书源、规则引擎、网络、持久化、搜索、阅读及 RSS 等核心逻辑 |
| `Tests/LegadoCoreTests/` | 核心行为与书源兼容测试 |
| `Tests/LegadoAppModelsTests/` | 页面模型回归 |
| `Tests/LegadoReaderTests/` | iOS 阅读器与网页桥接测试 |
| `Tests/LegadoReaderUITests/` | 模拟器 UI 与阅读链路测试 |
| `App/Resources/` | 默认 TXT 目录规则、HTTP TTS 配置和第三方许可证 |
| `scripts/` | 自检与源码导出 |

## 本章评论

在书源编辑器的「评论」里填写当前章的评论地址和解析规则。下例适用于评论接口返回 `{"comments":[{"id":"c1","author":"读者","body":"留言"}],"next":"/comments?p=2"}` 的书源。

```json
{
  "ruleReview": {
    "reviewUrl": "{{chapter.url}}/comments",
    "reviewList": "$.comments",
    "idRule": "$.id",
    "authorRule": "$.author",
    "contentRule": "$.body",
    "nextReviewUrl": "$.next"
  }
}
```

`reviewList` 在整个响应上执行，`contentRule`、`idRule`、`authorRule`、`avatarRule` 和 `postTimeRule` 在每一条评论内执行。接口返回空数组时，阅读器显示「本章暂无评论」。末页可省略 `next` 或返回 `null`。只有用户点「加载更多」时才请求下一页，翻页链接须与评论接口同源。

地址模板可使用 `{{chapter.url}}` 和书源已保存的书籍、章节变量。识别到起点或番茄的官方章节链接时，可用 `{{reviewChapterId}}` 取得原始字符串章号。起点章节路径含书号，番茄可从官方书籍详情地址取得书号，均可用 `{{reviewBookId}}` 引用。单独提供 `reviewUrl` 时，阅读器可在应用内打开普通 HTTP(S) 评论网页，网页可使用浏览器自身的登录会话。

## 验证命令

```sh
swift test --disable-sandbox
xcodebuild -project Legado.xcodeproj -scheme Legado \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath DerivedData CODE_SIGNING_ALLOWED=NO build
```

完整本地自检：

```sh
sh scripts/self-check.sh
```

首次运行可先在 Xcode 解析包；自检的 App 构建阶段固定使用已解析依赖。可用 `LEGADO_DERIVED_DATA_PATH` 和 `LEGADO_SOURCE_PACKAGES_PATH` 指定已有缓存。

阅读器测试在 Xcode 选择 `LegadoReaderTests` / `LegadoReaderUITests` Scheme 和具体模拟器运行。联网书源测试需要显式配置对应环境变量，默认核心回归主要采用自造响应，不能将其通过解读为所有线上书源均可用。

CI 使用 `.github/workflows/ci.yml`，分为核心回归、模拟器编译和关键 UI 链路。`scripts/ci-select-xcode.sh` 选择已安装且 iPhoneSimulator SDK 至少为 27.1 的最高版本 Xcode；仓库基线为 Xcode 27.2 / iOS 27.2 SDK。SDK 27.1 是编译所需的最低版本，运行时可用性判断无法代替它。托管 runner 未安装兼容 Xcode 时会明确失败，需要更新镜像或使用有兼容 Xcode 的 runner。失败日志与结果包保存在 `.ci/` 并上传为工作流附件。

本地可用 `scripts/ci-local.sh core`、`scripts/ci-local.sh compile` 和 `scripts/ci-local.sh ui` 分别执行。UI 脚本自行启动并清理本地搜索、订阅夹具服务，覆盖搜索到正文、本章评论、订阅导入以及跨章位置恢复。章节边界用例通过 Debug 专用的 `-uiAutomationLocalBookImport` 和 `LEGADO_UI_LOCAL_BOOK_TEXT` 调用真实本地导入流程，不依赖系统 Files 的最近使用状态。

备份从「我的 → 文件与存储 → 备份与恢复」进入。归档包含书架与进度、书源、订阅、规则、书签、阅读记录、本地书籍及阅读外观；登录信息、设备缓存和离线下载内容保留在设备。恢复先验证 ZIP 路径、大小、摘要和格式，再在写入隔离期间提交数据并重载模型。WebDAV 密码保存在 Keychain，服务器地址与目录在本机设置中保存。

「其他设置 → 翻页性能」记录当前设备上的输入至 Metal drawable 实际呈现、呈现帧间隔、准备耗时与缓存命中，汇总保留有限样本并可导出 JSON。drawable 未提供有效呈现时间时显示不可用，不以 CPU 完成时间代替；模拟器数据用于定位问题，不能据此宣称真机帧率或触屏至显示的端到端时延。

简繁转换仅改变显示文本，正文文件和已存进度、书签、备注继续使用原文 UTF-16 位置。书架的「已读完」依赖真正到达末页或正文末端的记录，进入最后一章不会直接完成；来源追加章节后会重新归入「在读」。

书源、本地 TXT / EPUB 和阅读字体的文件选择回归需要先在已启动的测试模拟器中准备文件共享应用（将下方 UUID 换成实际值）：

```sh
LEGADO_TEST_DEVICE="模拟器 UUID"
sh scripts/prepare-source-import-fixture.sh "$LEGADO_TEST_DEVICE"
xcodebuild -project Legado.xcodeproj -scheme LegadoReaderUITests \
  -destination "platform=iOS Simulator,id=$LEGADO_TEST_DEVICE" \
  -only-testing:LegadoReaderUITests/ReaderScrollGestureTests/testFontPickerInstallsSelectedTrueTypeFile \
  -only-testing:LegadoReaderUITests/RuleEditorUITests/testJSONFilePickerOffersOpenAndImportsSelectedFiles \
  -only-testing:LegadoReaderUITests/RuleEditorUITests/testBookshelfFilePickerImportsTXTAndEPUBAndDisablesJSON \
  -only-testing:LegadoReaderUITests/RuleEditorUITests/testFileManagementFilePickerImportsTXTAndEPUBAndDisablesJSON \
  -collect-test-diagnostics never CODE_SIGNING_ALLOWED=NO test
```

独立测试应用提供 JSON 书源、TXT / EPUB 小说样本，以及从本机 macOS 复制的测试用 TTF 字体。此回归检查取消后重新打开、书源 JSON 多选、本地 TXT / EPUB 可选且 JSON 不可选、导入确认、最终保存、EPUB 正文、插图与目录跳转。

测试夹具仅在内容变化时原位写入文件，保持文件标识稳定。iOS 26 模拟器的 Files 提供器可能在样本被原子替换后返回「文件不存在」，导致已勾选文件未回传；遇到旧夹具残留时，卸载模拟器中的「书源导入测试」后重新运行准备脚本。

RSS 的导入、源内搜索、分页、正文、收藏以及重启恢复可通过本地自造响应回归，避免依赖第三方网站。先在一个终端运行 `python3 scripts/fixtures/rss-flow-server.py`，再在 Xcode 选择 `LegadoRSSFlowUITests` Scheme 和模拟器运行；也可用 `xcodebuild -project Legado.xcodeproj -scheme LegadoRSSFlowUITests -destination 'platform=iOS Simulator,id=模拟器UUID' CODE_SIGNING_ALLOWED=NO test`。该服务仅监听本机 `127.0.0.1:18763`，测试结束后按 Ctrl-C 停止。普通 UI Scheme 默认跳过此用例。

RSS 界面回归还验证正文的手动刷新确实重新请求网络。核心与页面模型回归覆盖查询隔离、刷新失败后的分页重试、重定向链接、文章变量、并发开关、书签与阅读记录保存顺序，以及自动更新过程中删除规则订阅；这些用例均使用临时数据库和自造响应，不访问个人书架。

订阅源回归需要检查：取消导入不写入数据库；确认只保存所选候选，更新保留自定义名称、分组、启用状态和排序；单网页源解析 `sortUrl` 的 JavaScript 和「名称::地址」。从订阅网页点击一键导入或新窗口链接时，应进入对应配置类型的确认流程。规则订阅中的「订阅源」与首页内容入口分别验证。首页检查图标、无图标占位、分组、停用源管理，以及普通 iPhone 和 Duo 上的自适应列数。

## 兼容性验证

最低部署版本为 iOS 15.0。`App/Compatibility.swift` 为导航、分享、照片选择和弹窗提供兼容实现；新增系统 API 时需保留最低版本路径。调试构建可用 `-uiLegacyCompatibility` 启动参数在新系统上执行旧版界面分支，对应回归位于 `Tests/LegadoReaderUITests/`。这些测试不能替代 iOS 15 真机或模拟器实测。

搜索调度与缓存回归见 `Tests/LegadoCoreTests/SearchPerformanceTests.swift`，包括复杂书源限流和普通书源的及时执行；这些测试验证行为，不提供真实网络速度排名。

### iPhone Duo

- iOS 27.1 起，书架、文本阅读器和原排版 EPUB 使用系统工具栏。用 Device Hub 切换外屏、内屏横向及内屏竖向，检查栏位、更多菜单和系统安全区。
- 从 `-uiDemo -uiDemoReader` 进入演示阅读页。在线小说、TXT 和 EPUB 文本模式使用全窗口布局。外屏单栏，章名页眉按摄像头位置收窄，正文和页脚避开遮挡。内屏展开或竖折可显示双页，横折时上半屏阅读、下半屏显示进度控件。在「外观 → 阅读布局」切换自动、单栏和双栏，确认切换前读到的文字仍在当前页。用本地 EPUB 验证原排版，在退出再进入后检查续读。
- 关闭菜单后，外屏横竖向和展开内屏的正文应延伸到页脚上方。摄像头位于底部时，页脚放在同一高度范围内并横向避开摄像头。展开内屏分别检查全宽单栏和双页，竖向半折的单栏保留在折痕一侧。
- 从正式书架打开已导入的本地书，检查系统侧栏和进度控件显隐时正文不缩窄。保持阅读页打开，折叠到外屏再展开，在两块屏幕核对正文和页码。
- 在同一页打开和关闭菜单时检查页码与正文位置。折展或切换布局后，即使页码因重排改变，原先读到的文字也应留在视口内。朗读期间重排，检查继续朗读时是否跳段或重复。分别验证系统栏返回和边缘滑动返回，包括自动阅读开启时的边缘手势。
- `LegadoReaderTests/ReaderPagingGeometryTests` 验证多次调整视口后仍能定位到原文，恢复原尺寸时回到原页码，并覆盖双页进退、右页跳转和章末空白页。
- 在「仿真」模式录制单栏和双栏的前后翻页及跨章：纸张从侧边绕书脊弯曲，纸背和阴影随弯曲变化，标题与页码随纸张移动。双栏只翻动一张纸，落地后左右页保持连续；开启「减弱动态效果」时直接换页。背景图片、夜间配色和动画中途折展也需检查，避免黑底、残留纸层或阅读位置回退。
- `LegadoReaderTests/ReaderPanelLayoutTests` 在横向折痕和下半屏遮挡区域下，检查正文与进度控件的实际布局；`Tests/LegadoReaderUITests/ReaderScrollGestureTests.swift` 的 `testDuoNovelUsesWindowWidthAndKeepsThePageWhenOpeningTheMenu` 在 Duo 模拟器上运行，其他设备自动跳过。
- 在普通 iPhone 和 iPad 上确认横栏操作。加 `-uiLegacyCompatibility` 回归旧版菜单、目录和设置。

## 演示与公开截图

模拟器启动参数 `-uiDemo` 使用演示书架；`-uiDemoReader` 打开演示阅读页，`-uiDemoTab settings` 打开「我的」，`-uiDemoAbout` 打开关于页。部分演示入口仍保留 `settings` 参数名以兼容测试脚本。

提交截图前确认没有真实账号、个人书架或第三方付费正文。公开截图放在 `docs/images/`；`artifacts/`、构建缓存和原始测试日志仅供本地验证，已加入忽略清单。

## 导出源码

在多项目父仓库中开发时，可以运行以下命令导出本项目当前源码，排除父仓库历史、构建产物及签名文件：

```sh
python3 scripts/export-open-source.py /tmp/legado-ios-open-source
```

目标目录必须尚不存在。导出后检查内容，再用独立仓库管理；`.gitignore` 不会自动清理已经跟踪的文件。

## 维护应用源

`docs/altstore.json` 是 AltStore Classic、SideStore 和 LiveContainer 共用的应用源，固定地址为：

```text
https://raw.githubusercontent.com/Aminark/legado-ios/main/docs/altstore.json
```

源仅列出最新正式版，同时提供 `versions` 和旧客户端使用的顶层版本字段。版本号、构建号、最低 iOS 版本和隐私权限从实际 IPA 的 `Info.plist` 读取，下载地址、发布日期和更新说明来自 GitHub Release。目前由维护者在发布正式版后手动运行生成脚本并提交源文件。

1. 新版发布时，先在 Release 草稿中上传唯一的未签名 `.ipa`，再发布正式版。
2. 下载 GitHub 标记的 latest 正式版元数据及 IPA，运行下方生成与测试命令，检查 `docs/altstore.json` 差异后提交到 `main`。
3. 源文件发布后，客户端刷新源即可获取该版本的下载与更新入口。只提交源码或上传未发布的草稿不会更新应用源。

本地生成（需要 Python 3.9+；获取 Release 元数据时使用已登录的 GitHub CLI）：

```sh
source_update_dir=$(mktemp -d)
gh api repos/Aminark/legado-ios/releases/latest > "$source_update_dir/release.json"
source_release_tag=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["tag_name"])' "$source_update_dir/release.json")
gh release download "$source_release_tag" --repo Aminark/legado-ios \
  --pattern '*.ipa' --dir "$source_update_dir"
python3 scripts/update-altstore-source.py \
  --ipa "$source_update_dir/legado-ios-v0.1.15-build21-unsigned.ipa" \
  --release "$source_update_dir/release.json"
python3 -m unittest discover -s scripts/tests -v
```

请将示例 IPA 文件名换成实际下载的附件名。脚本会核对包标识、Release 标签与 IPA 版本、文件大小，以及 Release 提供的 SHA-256（如有），避免源指向与本地检查不一致的包。当前生成器针对本项目无扩展、无额外 entitlement 的未签名 IPA；改用签名包、增加扩展或 entitlement 时，需要同步完善权限提取，生成器会拒绝带签名资源、描述文件或扩展的 IPA。

发布后检查固定地址可匿名访问、图标和截图能正常加载，并下载源中 IPA 再核对大小、摘要和版本。客户端的添加源、安装、更新与签名流程需分别实测；源文件校验通过不代表已完成真机安装验证。

格式说明：[AltStore 源规范](https://faq.altstore.io/developers/make-a-source)、[SideStore 源字段](https://sidestore.io/sidestore-source-types/interfaces/Source.html)、[LiveContainer 源用法](https://livecontainer.github.io/docs/guides/sources)。

## EPUB 回归

`swift test --disable-sandbox --filter EPUB` 覆盖 EPUB 2/3 元数据、中文资源路径、同页锚点、无目录降级、书脊顺序、插图、损坏与加密文件、重命名导出、导入失败回滚和阅读进度恢复。样本均由测试自行生成，不依赖网络或第三方书籍。

核心解析器按需读取 ZIP 资源，不解压到磁盘；单资源上限为 32 MiB。它用于导入、书架元数据和文字朗读。EPUB 原排版阅读由 Readium 3.8.0 的 Streamer / Navigator 处理，保留 XHTML、CSS、SVG 和内嵌插图；不接入 DRM 解密服务。原排版位置和书签使用 EPUB locator 保存，旧的文字进度仍兼容。

`LegadoReaderTests/EPUBReaderIntegrationTests` 在 iOS 中实际渲染自造 EPUB，检查 SVG 封面、相对路径图片、外部 CSS、表格、目录跳转和字号变化后的续读。可通过 `xcodebuild -project Legado.xcodeproj -scheme LegadoReaderTests -destination 'platform=iOS Simulator,id=模拟器UUID' -only-testing:LegadoReaderTests/EPUBReaderIntegrationTests CODE_SIGNING_ALLOWED=NO test` 运行。真实书籍样例仅用于本机验证，不放进仓库。
