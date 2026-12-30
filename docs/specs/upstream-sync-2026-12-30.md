# 同步 Search 1.0.31 到 chaslui-dev

## 范围和方法

2026-12-30 将 ChasLui/Search 的 main 从 `9c20e42a8be695ea2066c4e65230edb42d37f8f3` 快进到 `92ae8dfb771c00b4b7eb3764d0001888b1a53f38`。同步后分别读取两个仓库的 main，确认提交一致。开发基线为 `c9fbb8cde6b2f6c25c565e6be61fa7ac5cc2c90f`。

按 `git rev-list --reverse --topo-order 9c20e42a..92ae8dfb` 核对 623 个提交，覆盖 694 个上游路径。合并提交 `c629f9d0` 按第一父提交核对。开发分支之前已逐项移植到 1.0.26，本次以对应镜像为三方比较基准，处理 91 个文件的 439 处冲突。开发分支用一个集成提交保留最终行为，下一轮从 `92ae8dfb` 开始比较。

共移植 462 项，按 fork 调整 152 项，按后续更正汇总文档 8 项。另有 1 项 CRX 长度检查已有更严格的实现，补入回归用例。没有延期项。515 个提交带有测试相关改动。表中列出各次上游补丁的代表文件、增删行数和核对入口。测试按受影响行为分组，再对集成结果分片验证。未单独构建每个中间提交。

## 需要保留的行为

- [横向标签栏](tab-bar-grouping-performance.md)继续按可见范围绘制并保留拖动中的标签。侧栏正常行接收点击，预览行保持只读。拖动测试从实际标签中心开始，覆盖滚动到源标签不可见后松手的过程。
- [界面语言](interface-localization-upstream.md)覆盖设置、菜单、欢迎页、更新说明和授权提示。查找测试在注册高亮的 Web.world 中读取计数。独立 WebKit 用例显示页面脚本环境会保留过期的高亮计数。切换语言时保留页面、表单、焦点和滚动位置。
- [扩展性能](extension-performance-upstream.md)保留 CRX3 校验、脚本缓存和按配置隔离的站外消息。覆盖 Safari 别名、端口转发、请求头规则和扩展代理。代理测试在同一任务组内发出 150 个请求，每 50 个间隔 5 毫秒，不等待上一组完成。保留生产超时和 150 个成功响应的断言。
- [扩展弹窗](extension-popup-motion-upstream.md)覆盖明暗外观、布局和跟随窗口移动。分屏探针在测试进程内显式开启位移动画，核对中间帧，不修改系统的减弱动态效果设置。
- [本地 CDN](local-cdn-upstream.md)继续不发布替换功能。规则和消息路径的变化没有启用本地资源替换。
- [窗口拖拽与平铺](window-drag-tiling-upstream.md)保留系统拖动入口和页面交互区域的边界。屏外窗口测试不能证明真实桌面的平铺行为。
- 分屏固定标签按保存的布局恢复。旧会话迁移保留配对，重开窗口时保留未匹配的固定标签。沉浸式翻译只在按住修饰键期间监听滚轮，以免阻断 WebKit 横向滑动。

## 本机验证

在 macOS 27.2.1、Apple Silicon、Swift 6.4.2 上执行。开发包使用独立目录和测试配置，使用临时签名。先验证相关套件和探针，再按四个 CI 分片回归。常规测试会按各用例的运行条件跳过部分项目，性能测试用 SPEED_OUT 另跑。

- `swift build`、`SEARCH_DEV=1 ./build.sh debug` 和应用包签名完整性检查通过。开发工具的 4 个单元测试和扩展文件的 5 个脚本检查单独通过。
- `python3 Tests/check-localization.py --base c9fbb8cd` 核对两种语言各 4,432 条字符串和 50 个复数条目。新增英文资源需要人工审阅的提示仍会输出。
- `python3 Tests/run-ci-tests.py --verify-sharding 4` 核对 3,930 个 XCTest，零遗漏、零重复。按 `CI=true SEARCH_TEST_JOBS=3 python3 Tests/run-ci-tests.py --shard K/4` 执行。固定标签拖动和切换焦点分别在独立进程运行。页面内存限制套件在其他测试结束后运行。
- 测试页直接载入新标签，避免与空白页竞争导航。页面内存限制用例自建的 WebKit 配置允许后台脚本执行。测试进程在运行期间请求用户发起的活动优先级，允许系统空闲休眠。
- 以下实机探针共 305 项。首次 Recall 检查在目标站点加载前取值，现等待来源和文档状态。分屏首次运行时系统启用了减弱动态效果，验证位移时使用测试进程的覆盖开关。表中记录修正后的结果。

| 范围 | 探针 | 通过 |
| --- | --- | ---: |
| 双窗语言切换 | i18n_switch | 24 |
| 页面翻译、双语 DOM 还原和重启 | translate_page，使用测试翻译器 | 66 |
| 分屏布局、多页、拖动和动画 | split_layout、split_many、split_view | 22 + 8 + 92 |
| 扩展编码、外部消息、后台请求、Recall 别名 | extension_encoding、external_messaging、extension_worker_fetch、extension_safari_name | 8 + 16 + 5 + 8 |
| 框架与后台端口、请求、规则、弹窗 | extension_framed_ports、extension_worker_ports、extension_own_requests、extension_header_rules、extension_popup_follow | 13 + 9 + 11 + 8 + 15 |

另用临时签名测试包检查 Agent 拒绝持久授权、单次授权及常规操作，138 项通过。该检查使用适配临时签名的探针，未覆盖正式签名应用的钥匙串持久信任。未实测 macOS 14 或 15、真实鼠标和系统平铺、真实翻译服务、正式安装更新及公证发布。

四片分别完成 956、1,173、869、932 项，均为零失败。高负载下，测试下载服务器原先每 16 KiB 等待 8 毫秒，4 MiB 响应会等待 256 次，有时超过 60 秒。改为每 64 KiB 等待 32 毫秒，保持标称速率、取消点、超时和内容断言。暂停续传、隐私下载及清除历史后恢复均已复测。

## Xcode 26.6 兼容性复验

[首轮远端 CI](https://github.com/ChasLui/Search/actions/runs/52698911914) 的四个测试分片和 DMG 构建都在集成提交 `ee22cbe4` 的 App.swift 第 1753 行报告类型检查超时。本机 Swift 6.4.2 编译通过。后续兼容性提交把 ContentView 的连续修饰符按覆盖层、外观、窗口通知及焦点和动画拆成四段。保留修饰符次序、闭包内容和每次求值的计数，未引入类型擦除。复验包含 35 个相关 XCTest、双窗切换语言 24 项和分屏布局 22 项，全部通过。后两组属于上表中的重复验收。

[第二轮远端 CI](https://github.com/ChasLui/Search/actions/runs/52702674666) 的四片均已编译。第一片通过，其余三片出现以下测试差异。后续只修改测试和运行方式。相关五个套件的 26 个用例在本机独立进程中通过。

- 第二片的 TabPace 测试耗时 5.09 秒，收到 7 次通知。改为按同一起点调度 30 轮输入，并在并发测试完成后运行。保留 60 次变更、两页共用刷新节奏和最多 6 次通知的检查。
- 第三片的两种标签行都测得 72 个新增红色像素。沿用 RestingInkTests 的双倍分辨率位图，保留超过 80 个像素的要求。导航测试独立运行，在模拟忙碌页面前确认 Web.world 已读到页面的横向滚动限制，仍检查松手后没有后退。
- 第四片的后台 PDF 宽度占比为 0.381，随后导出测试报告可见窗口。两组分别在独立进程运行。后台加载前核对视图尺寸，挂入窗口前核对加载地址和完成状态。保留宽度超过 80% 和导出时无可见窗口的检查。

[第三轮远端 CI](https://github.com/ChasLui/Search/actions/runs/52706374819) 已通过第二片、圆环、滑动和 PDF 导出检查。独立进程中的后台 PDF 宽度占比仍为 0.381。接下来的测试改动没有修改应用。

- 在宽 400 和 1,000 点、高 700 点的窗口分别加载同一份三页 PDF。以先挂入窗口再加载为对照，要求后台加载后显示的宽度占比与对照相差不超过 0.02。原来只检查 1,000 点窗口的占比超过 80%。现在按窗口宽度和整份文档等比放入窗口高度时的宽度取较小值，要求超过该值的 80%。窄窗仍按窗口宽度检查。宽窗允许 WebKit 按整份文档适配，仍核对页面创建尺寸。
- 代理突发用例只收到 64 个响应。将代理和分屏拆分测试安排在并发阶段结束后，保留全部 150 次请求和生产限值。3 核 CI 运行器每片默认用一个测试进程。原有 SEARCH_TEST_JOBS 覆盖开关仍可用。
- 分屏拖动不在连续移动间等待定时器，仍通过停留 500 毫秒验证拆分。侧栏在按下前执行布局。分屏落点单独运行，避免继承其他套件最近 10 秒的按下状态。Markdown 等重载完成再后退。隐藏框架测试允许后台脚本运行，保持 1.5 秒的缩放验证期限。
- 本机七组相关检查共 75 项通过。再验四片分配，3,930 项无遗漏、无重复。

[第四轮远端 CI](https://github.com/ChasLui/Search/actions/runs/52709500049) 的 PDF、代理和分屏检查通过。第三片在页面加载时误后退，第四片在侧栏滚动到底后没有将标签放到最后。

- 在原有的 10 毫秒手势间隔之外，增加 40 毫秒间隔，让手势持续超过 180 毫秒的提示等待期。让页面忙碌 2.1 秒。修复前本机复现历史条目消失和加载停止。现在，已提交且仍在加载的文档如果没有答复，松手后等待超时就取消导航。后退提示仍能正常显示。保留已确认的快速后退路径。
- 侧栏拖动用同一个模拟指针更新窗口坐标和屏幕坐标。文件夹预览使用模拟指针时忽略实体鼠标按键。真实指针仍受按键状态限制。本机导航、拖动、文件夹和分屏共 62 项通过。
- 隔离开发包通过签名校验。滑动意图 7 项、表格 24 项和滚动容器 10 项通过。单页应用的隐藏窗口没有系统键盘焦点。原先向事件队列投递 ⌘[ 时有 11 条断言失败。改用现有 keyeq 路径，由窗口快捷键处理器和 WebKit 依次处理。保留六种页面在滑动和按键后对地址、内容和历史状态的全部 48 条断言。
- 因修复涉及应用行为，CI 构建号从 1.0.31-beta.4 递增到 1.0.31-beta.5。保留上游版本号。未执行正式发布。

[第五轮远端 CI](https://github.com/ChasLui/Search/actions/runs/52714103448) 的前三片通过。第四片只剩 RowCarryTests 的末位断言失败。相同版本在本机四片完成 3,930 项，零失败。

侧栏已滚到底，但仅统一模拟指针没有消除远端落点差异。原测试将手停在滚动视图外框底边上方 6 点。按每行 30 点、经过下一行 75% 时换位计算，这个坐标距阈值仅约 1.5 点。现在先完成布局，再将手停在可视区底边内 1 点。松手前检查有滚动距离、确实到达文档末端且没有分屏预览。松手后检查原标签位于第 30 位且为最后一项。将这一组放在并发阶段结束后独立运行。本机 23 项通过，另在三个独立进程中重复末位用例，均通过。四片分配仍无遗漏或重复。这次只修改测试和说明，未更改应用或构建号。

[第六轮远端 CI](https://github.com/ChasLui/Search/actions/runs/52716805014) 的四个测试分片均通过。本机复跑时，GroupPeekTests 的两项窗口检查读到了实体鼠标按下状态。为该套件创建测试浏览器时注入模拟指针，结束后恢复原值。保留对窗口状态的断言。标签组、悬停和固定文件夹三组共 24 项通过。应用代码未变。

[第七轮远端 CI](https://github.com/ChasLui/Search/actions/runs/52719730969) 的四片和 DMG 均通过。本机第一、二、四片通过。第三片在三屏环境中检查小窗恢复时假定了主屏。应用按指针所在屏幕选择位置。与新开小窗的测试一致，改为查找完整容纳窗口的可见区域，并验证回退位置和尺寸。新标签页在跨空间切回时的焦点检查在同一批次两次失败，单独运行通过。将 NewTabFieldFocusTests 放入独立进程，保留切回时的焦点和首字符输入断言。小窗 14 项通过，焦点 20 项连续三次通过，第三片 869 项复验零失败。只改测试及说明。

[第八轮远端 CI](https://github.com/ChasLui/Search/actions/runs/52724631119) 的第一、二片和 DMG 通过。第三片在跨空间返回空白标签时丢失首字符。第四片的 PAC 查询计时、智能缩放和 Markdown 后退检查失败。

- 将焦点测试放入独立进程后，仍能复现首键丢失。跟踪发现，同一空白标签的一个输入框已离开窗口，仍登记为当前输入框。另一个仍在窗口内，因登记不符而忽略焦点请求。现在只允许当前浏览器窗口中可接收按键、未隐藏的同页输入框接管已结束编辑且已离开窗口的输入框。保留活动标签和窗口检查。新增双输入框用例在修复前有三处断言失败，修复后通过。整组 21 项连续通过四次。应用变更使 CI 构建号递增到 1.0.31-beta.6。
- 独立开发包通过地址栏 56 项检查，覆盖 ⌘T、⌘L、草稿恢复和移动时失焦。系统启用减弱动态效果时，四次空间滑动都到达目标空间，但没有动画。通过测试命令在探针进程中启用动画后，13 项检查通过。未改系统设置。
- PAC 测试先单独检查脚本加载结果，再对包含五次慢查询的请求计时。保留 3 秒上限和生产超时。智能缩放测试允许隐藏页面调度脚本，等到加载结束、滚动就位且能生成快照后检查动画。Markdown 后退测试将新页面挂到屏外窗口，结束时卸下，保留 5 秒时限。PAC 和智能缩放各自独立运行。
- 新用例使四片共计 3,931 项，分配为 948、1,186、861、936 项，无遗漏和重复。重新分组后，下载面板测试会与使用屏外窗口的测试共用进程。将 DownloadsOpeningTests 放入独立进程，保留每项结束时检查整个进程没有可见窗口的断言。

本机第一、二片通过。第三片的清除历史后续传和第四片的拒绝下载目录后同时下载曾各超时一次。两项未改代码和时限，独立进程复验分别用时 3.12 秒和 5.36 秒，均通过。下载面板 12 项独立通过。第三、四片整片复验分别完成 861 项和 936 项，零失败。两次下载超时的原因尚未确定。

[第九轮远端 CI](https://github.com/ChasLui/Search/actions/runs/52734282824) 的第一、三、四片通过。第二片仅有 PinAwakeRingTests 失败。关闭保活圆环的截图比对多出 968 个红色像素，要求少于 20 个。

原测试在选择固定标签前就设定了示例地址，选择时会触发 WebKit 导航。侧栏在加载时用进度环替换图标。本机新增两处检查，确认两张对照图都有标签处于加载或失败状态。现在先选中标签并构建空白视图，再设置用于匹配保活站点的地址。截图时检查标签没有加载或报错，且隐藏圆环后站点仍保活。保留原像素阈值。圆环三项独立运行两次均通过，第二片 1,186 项复验零失败。未修改应用。

[第十轮远端 CI](https://github.com/ChasLui/Search/actions/runs/52737428940) 的前三片通过。第四片中，列表滚到底且没有分屏预览，首个标签松手后仍落在第 29 位，应为第 30 位。第五轮的落点调整没有消除问题。

本机打开动画后按正常帧率重试七次均通过。在两次布局更新之间连续执行多步滚动，修复前两次都已滚到底，标签却停在第 10 位。垂直滚动到顶或到底时，EdgeScroll 现在先完成窗口内容布局，再向窗口发送拖动事件。中途滚动和横向滚动不增加这次布局。保留原用例，新增连续滚动用例。两种场景各通过三次，RowCarryTests 共 24 项通过。四片分配为 948、1,186、861、937 项，共 3,932 项，零遗漏、零重复。

重建独立开发包，验证签名完整性。隐藏探针中，侧栏滚动通过 38 项，固定标签移入、移出及跨空间状态通过 29 项。后者验证放下标签后的行为，未使用实体鼠标。CI 构建号递增到 1.0.31-beta.7。

[第十一轮远端 CI](https://github.com/ChasLui/Search/actions/runs/52740782098) 的第一、二、四片通过，包含全部 24 项 RowCarryTests。第三片的 Markdown 历史导航检查等待 Index 五秒后标题仍为空，WebKit 仍在加载。本机四片 3,932 项零失败，未复现远端超时。

页面可能在开始等待后才创建。测试现在在等待期间挂接新视图，逐步核对实际文件地址、标题、窗口和两种加载状态，失败时标明具体导航步骤。仅将 CI 中这个用例等待 HTML 页面完成加载的上限从 5 秒调整到 15 秒。本机默认仍为 5 秒。未修改应用超时、草稿保存或历史导航行为。MarkdownRoutingTests 九项分别在 CI 与本机时限下共运行三次，历史导航用时 0.84 至 1.04 秒。第三片 861 项复验零失败。

[第十二轮远端 CI](https://github.com/ChasLui/Search/actions/runs/52744504525) 的前三片通过，包含 Markdown 历史导航。第四片的下载目录拒绝用例曾在本机出现相同超时。第一个文件已完成，第二个停在 0 字节。现有日志无法确定停滞原因。

原测试先后向同一地址发起两个请求，未检查两者是否都遇到目录拒绝。改为并发请求两个本地地址，仍由 WebKit 下载同名文件。新增检查要求两项都曾被拒绝，重试后保留两份不同文件名的完整内容。保留一次询问、第三次下载沿用新目录和超时时限。五次独立进程验证均通过，第四片 937 项通过。仅修改测试，未覆盖同一地址发生停滞时的恢复行为。

[第十三轮远端 CI](https://github.com/ChasLui/Search/actions/runs/52747605492) 的前三片通过。第四片再次出现第二项停在 0 字节的超时。更换请求地址没有解决问题。上游 `2d005046` 也曾观察到 WebKit 拒绝回调受时序影响。日志不能确认这次停在哪一个回调。

保留真实只读目录和同一下载地址。测试代理将目标选择交给浏览器，分别接收两次 WebKit 拒绝，核实路径、错误类型和零字节状态，再连续交给浏览器，让它同时处理两项失败。继续检查一次询问、两个完整的同名文件分别落盘和第三次沿用新目录。新用例独立运行三次通过，第四片 937 项零失败。这项测试分开验证系统拒绝和应用并发恢复，不再依赖系统同时交付两次拒绝。原同址并发场景在本机也通过三次，但远端偶发停滞的原因仍未证实。未更改应用或延长下载时限。

[第十四轮远端 CI](https://github.com/ChasLui/Search/actions/runs/52750237559) 的前两片通过。第三片在静音后没有检测到视频的播放记录。检查函数在视频未静音时可以直接返回真。此时记录播放状态的事件可能还没有送达。测试先等待视频在播放时收到 `volumechange`，核对未静音状态，再静音并验证历史记录和离开应用后的浮窗。

第四片在等待第二次拒绝回调时超时。浏览器已给两项下载分配目标，两项均为零字节，测试尚未交付错误。保留第一次真实 WebKit 拒绝。第二次由测试代理尝试向分配的只读路径写文件，将文件系统实际返回的错误交给浏览器，并取消这一次 WebKit 写入。仍用真实 WebKit 重试两项下载，核对一次询问、不同文件名、完整内容和记住目录。该用例不保证 WebKit 交付第二次拒绝回调。未修改应用的下载行为或视频策略。

下载和浮窗用例分别在独立进程中连续通过三次。第三片 861 项、第四片 937 项复验零失败。

[第十五轮远端 CI](https://github.com/ChasLui/Search/actions/runs/52753542961) 的前三片通过，第四片下载恢复通过。侧栏取消多选后只剩一项，按下鼠标时未立即切换到该标签。开发分支把多选状态单独存入 `SelectionState`。回流后侧栏遗漏了 `SelectionWatch`，导致按下时仍可能使用上次绘制的状态。横向栏仍有订阅，但视图比较没有区分同一个标签单独选中和与其他标签一起选中。

新增用例要求在多选时按住普通行或固定标签保留选择，松开才切换。修复前两项各失败三次。横向栏从多选减到单选后，按下即切换的用例三次中失败两次。恢复可交互侧栏行、两种固定方格的多选订阅，预览行保持只读。横向栏将是否与其他标签同时选中纳入视图比较。原用例和三项新增用例连续三轮通过。CI 构建号递增到 1.0.31-beta.8。

重建独立开发包，签名完整性检查通过。复测侧栏滚动 38 项、固定标签拖动 29 项，均通过。横向栏四组 SpeedBenchTests 复验通过，分组 20、200、600 页和不分组 200 页的选中耗时 p50 分别为 8.31、9.87、13.49 和 20.20 毫秒。机器负载不同，不将这组读数用作提速结论。

本机以 `CI=true SEARCH_TEST_JOBS=1` 运行四片。分片核对共 3,935 项，无遗漏或重复。前三片 934、1,170、893 项零失败。第四片下载目录拒绝用例在重试阶段出现一次传输失败，一项已经写入 2,646,508 字节，另一项完成。与此前零字节等待拒绝回调的现象不同。没有再修改下载代码、测试条件或时限。单项复验三次和完整第四片 938 项均通过，未能确认传输失败的原因。

## 性能抽样

同机按基线、回流版交替运行两轮。两边用相同脚本和 100 个标签，第一轮参数为 `--only idle,select,newtab,scroll,visited`。第二轮基线的滚动请求超过 25 秒，改在两个版本上分别运行 `--only idle,select,newtab,visited` 和 `--only scroll`。旧版没有新版空间切换探针所需的计数，因此只比较共有场景。表中耗时单位为毫秒。

| 版本 | 恢复 restoreMs | 再次选中 longestMs | 新建 longestMs | 滚动 longestMs | 空闲应用 CPU | 访问后已创建页面 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 基线 1 | 75.6 | 90.3 | 139.5 | 2513.0 | 0.1% | 16 |
| 回流 1 | 75.4 | 78.4 | 295.8 | 1517.8 | 0.1% | 16 |
| 基线 2 | 73.8 | 95.6 | 386.9 | 41.0 | 0.1% | 16 |
| 回流 2 | 100.8 | 81.8 | 300.9 | 14.8 | 0.7% | 16 |

横栏 SpeedBenchTests 的 4 个用例单独执行。选中耗时 p50 按分组 20、200、600 页和不分组 200 页排列，分别为 8.95、14.16、12.75、19.37 毫秒。

两轮中回流版再次选中的最长耗时都较低。新建标签调用本身的耗时分别从 39.7、74.8 毫秒升至 105.7、78.7 毫秒。恢复和空闲 CPU 的第二轮读数也较高。两版都曾遇到滚动请求超时。第一轮与其他工作共享机器，第二轮单独滚动时还没有访问前一组页面。只在同一轮内比较，不据此判定稳定提速或排除性能回退。

## 逐提交核对

| 序号 | 提交 | 上游标题 | 处理 | 代表文件和增删行数 | 依据或验证入口 |
| ---: | --- | --- | --- | --- | --- |
| 1 | `a32c109e` | Showing the bookmarks no longer empties their names (#2175) | 移植 | Bookmarks.swift (+53/−3) | testShowingTheListKeepsEveryName |
| 2 | `2600426f` | Split View: Add Page to Split View takes a key of its own, and grows a split to four (#2182) | 移植 | Shortcuts.swift、Browser.swift 等 3 项 (+45/−1) | testAddPageKeyGrowsASplitAndNeverSeparatesIt |
| 3 | `af25de38` | Pages loading in a tab stay in Search, never handed to a site's web app (#2159) | 移植 | Browser.swift (+32/−1) | testAllowNeverTriesTheSitesApp |
| 4 | `8e664997` | ⌘T from a page keeps the keys in the new tab's field with The field in the middle of the window on (#2150, #2149) | 移植 | Omnibox.swift (+111/−1) | testFieldOfPageJustLeftDoesNotTakeOverFromNewTabsField |
| 5 | `0d485be5` | A renamed tab comes back from ⇧⌘T with its name | 移植 | Browser.swift (+86/−4) | testReopenedTabKeepsItsName |
| 6 | `5a4458e1` | PageSaveTests: open the page as an address, and close the window after | 移植 | PageSaveTests.swift (+18/−2) | PageSaveTests.swift |
| 7 | `09b600d3` | Floating video: stays on screen when dragged to an edge (#2030) | 移植 | Float.swift (+114/−2) | testDraggingStopsFlushAgainstTheScreensEdges |
| 8 | `7a3d2226` | A Downloads side panel shortcut, unassigned until you give it a key | 移植 | Shortcuts.swift、AddressCommands.swift 等 3 项 (+50/−1) | testTheDownloadsPanelShortcutCanBeAssignedAndToggled |
| 9 | `ac0f353a` | ShortcutTests: a link let load is WebKit's allow kept in Search since #2159 | 移植 | ShortcutTests.swift (+4/−4) | ShortcutTests.swift |
| 10 | `6af93de0` | Export as PDF saves a PDF open in a tab whole, as it came (idea 1865) | 移植 | Browser.swift (+89/−0) | testExportOfAnOpenPDFKeepsEveryPage |
| 11 | `c7da11a9` | Space buttons: a right click on any space's button or dot brings up the space menu (#2144) | 移植 | Spaces.swift (+11/−0) | private struct SpaceButton: View |
| 12 | `8c6634ea` | Spaces: a fourth strength, Bold, the colour laid on nearly whole as Arc paints a space (#2145) | 移植 | Spaces.swift、Design.swift 等 8 项 (+71/−11) | testBoldIsStrongestAndKeepsTheChromeLegible |
| 13 | `53afd612` | Space name above the tabs (Settings › Spaces & Pins), off by default (#2156) | 移植 | Side.swift、Prefs.swift 等 4 项 (+53/−0) | struct SideBar: View |
| 14 | `3c0daee1` | Space name above the tabs: a test that it is off by default and needs spaces (#2156) | 移植 | SpaceHeadingTests.swift (+31/−0) | testOffByDefaultAndOnlyWithSpaces |
| 15 | `3511aacd` | Glass: ⌘L/⌘K's field and list and the ⌃Tab switcher are glass too (#2092) | 移植 | Glass.swift、TabSwitcher.swift 等 4 项 (+63/−5) | struct GlassGround: View |
| 16 | `6c13f21e` | Tabs across the top come forward when the button goes down (#2167) | 移植 | TabBar.swift、Bench.swift (+124/−44) | testStripPillSelectsOnPressWithoutEditingOnRelease |
| 17 | `322e935f` | A row carried down the column moves the tabs once, when it is let go (#2153) | 适配 | Side.swift、Bench.swift 等 3 项 (+247/−7) | 上游把侧栏拖动改为预览落点、松手时一次提交。本次回流在分组虚拟化的 ColumnPlan 和 GroupWindow 中保留预览，拖动期间只更新 insertion，最终由 RowPlacementGesture 提交，避免重排破坏行高缓存。 testCarryingARowPublishesNothingUntilItIsLetGo |
| 18 | `969f27ea` | SidebarPressTests: a row carried down the column moves the tabs once let go, a pin still under the hand (#2153) | 移植 | SidebarPressTests.swift (+7/−1) | SidebarPressTests.swift |
| 19 | `f148a34c` | Auto-play: Safari's three choices in Settings | 适配 | Tab.swift、SettingsIndex.swift 等 7 项 (+125/−28) | 自动播放三种选项接入设置与 Tab 的页面策略，保留本地化标签。 autoplay_setting.py |
| 20 | `97220bc0` | Single-key navigation on pages, off unless turned on (#2032) | 适配 | ModernKeys.swift、ShortcutsPage.swift 等 9 项 (+502/−9) | ModernKeys 使用已有脚本缓存，在主框架文档完成后注入。 testSingleKeyNavigationIsOptionalAndPersists |
| 21 | `64fe53e9` | Auto-play: unit tests for the three choices and the keys they keep (#2161) | 移植 | AutoplayChoiceTests.swift (+56/−0) | testDefaultIsStopMediaWithSound |
| 22 | `801b5088` | autoplay_setting.py: a tab behind counts as playing only once a video's time moves (#2161) | 移植 | autoplay_setting.py (+5/−2) | autoplay_setting.py |
| 23 | `60f3ea25` | Apple Passwords in Settings names Fill in sign-ins, which its suggestions need (#2071) | 适配 | ApplePasswordsSettings.swift、SettingsIndex.swift (+36/−5) | 在密码设置中沿用已有的自动填充设置名称。 testConnectedDetailNamesTheSettingWhenSuggestionsAreOff |
| 24 | `5abab2f7` | The column of icons opens its titles over the page, and turns in a hover's time (#2148) | 移植 | Side.swift、SideIcons.swift 等 9 项 (+565/−98) | testTheTitlesOpenWithoutMovingWhatIsOnScreen |
| 25 | `18b37e5b` | An extension's redirect whose pattern has an optional part keeps its \3 and \4 | 移植 | ExtensionShims.swift (+257/−6) | dnr_redirect_optional.py |
| 26 | `611005d9` | Redirect groups: a group added around another comes before it, one added inside a choice leaves the rule whole, a written backslash stays text; unit tests (#2174) | 移植 | ExtensionShims.swift (+66/−7) | testAnOptionalUncountedGroupIsNumbered |
| 27 | `41df0def` | Extension command keys WebKit refuses (⌘;) are refused in Shortcuts and never handed to WebKit, so a saved one can't stop Search at launch (idea 1864) | 移植 | Shortcuts.swift (+83/−4) | testLettersDigitsCommaAndFullStopSuit |
| 28 | `755059d8` | Sync with iCloud: a new space isn't deleted by another Mac's older spaces list | 移植 | ICloudSync.swift、SYNC.md (+156/−0) | testANewerListFromAMacThatNeverSawOurNewSpaceKeepsIt |
| 29 | `e8dce88e` | Sync with iCloud: no spaces merge without an agreed list, so a space deleted on another Mac still goes after the update | 移植 | ICloudSync.swift (+29/−4) | testWithNothingAgreedYetADeletionElsewhereStillGoes |
| 30 | `4d2b6735` | Spaces: a swipe between spaces is one motion (#2171) | 移植 | WashMix.swift、PeekBeyond.swift 等 14 项 (+857/−39) | profiles_one_window.py、space_swipe_colour.py 等 3 项 |
| 31 | `30c0c91d` | Another profile's tabs drawn for a swipe never open that profile's store: an empty in-memory one of no profile's (PeekBeyond); an empty debug if left out | 移植 | Tab.swift、PeekBeyond.swift 等 3 项 (+41/−4) | testADrawnTabHasAnEmptyStoreOfNoProfile |
| 32 | `c3783a87` | chrome.proxy: a proxy Search can't follow is refused when set | 移植 | ExtensionProxy.swift、ExtensionShims.swift (+264/−3) | testPACAnswersAreReadInOrderAndWhatCantBeFollowedIsSkipped |
| 33 | `9a98e6d8` | chrome.proxy: a server with a port out of range, a bad host or an unusable scheme is refused, never clamped or half followed (#2176) | 移植 | ExtensionProxy.swift (+21/−3) | ExtensionProxyTests.swift |
| 34 | `cc48998b` | chrome.proxy: fixed_servers is refused when set too, until Search routes an extension's proxy (#2176) | 移植 | ExtensionProxy.swift、ExtensionShims.swift (+35/−5) | ExtensionProxyTests.swift |
| 35 | `67ea5484` | Bookmarks: the #2175 fix also ends the beep on every row scrolled into sight (#2184) | 移植 | BookmarkOutlineNamesTests.swift (+4/−2) | BookmarkOutlineNamesTests.swift |
| 36 | `32ce092f` | Sync with iCloud: the agreed spaces list is what iCloud holds, not the list here | 移植 | ICloudSync.swift (+110/−7) | testOneMacsOwnListStampedAheadKeepsANewSpace |
| 37 | `c93c3417` | Sync with iCloud: joining an iCloud with no spaces list agrees on none | 移植 | ICloudSync.swift (+20/−3) | testJoiningAnEmptyICloudAgreesOnNothing |
| 38 | `b48b8885` | Bookmarks page: New Bookmark… saves a typed address with a name (#2228) | 适配 | Spaces.swift、Bookmarks.swift (+94/−1) | 新建书签对话框同时保留自填名称和地址输入框。 testSavesTheTypedAddressAndName |
| 39 | `4dd00749` | Toggle Floating Sidebar: a shortcut, unassigned by default, brings the folded sidebar out over the page (#2229) | 移植 | Fold.swift、Browser.swift 等 5 项 (+172/−6) | testAssignedShortcutFloatsAndDismissesOnlyTheHiddenSidebar |
| 40 | `e15fc976` | Always show the address bar: ⌘L can open the floating field instead, off by default (#2231) | 移植 | Browser.swift、AddressLine.swift 等 6 项 (+108/−14) | testCommandLCanFloatWithTheBarVisibleInEachLayout |
| 41 | `c1c226c2` | Landing #2228/#2229/#2231: keep the Bookmarks page's empty-state hint, CHANGELOG credits | 适配 | Bookmarks.swift (+4/−4) | 应用最终空列表提示并保留翻译入口。 |
| 42 | `8cef28cc` | Clear History: choose how far back, with the last 24 hours, 7 days, 30 days or a custom start (#1835) | 适配 | Recall.swift、Browser.swift 等 6 项 (+146/−45) | 时间范围选项和清理结果接入语言资源，复用历史索引维护。 testSpanTitlesMatchMenuOrder |
| 43 | `7203d97b` | Bookmarks bar stays under the address row above the page with the column folded (idea 1903) | 移植 | BookmarksBar.swift (+64/−3) | testTheBarStaysUnderTheAddressRowWhenFolded |
| 44 | `79472853` | Settings: reorder spaces from Settings | 适配 | SpaceSettings.swift、Profiles.swift 等 4 项 (+184/−6) | 按 profile 写回空间顺序，设置列表沿用现有空间名称。 testSpacesAreFoundByReorderOrArrange |
| 45 | `bceeb9ea` | Keep selected tabs on the first Clear (#2225) | 移植 | Browser.swift、SettingsIndex.swift 等 3 项 (+50/−8) | testClearKeepsCommandPickedTabsOnFirstClickAndClearsThemOnSecond |
| 46 | `d9dc5612` | Add Bookmark All Tabs to the Bookmarks menu (#2226) | 适配 | Spaces.swift、Browser.swift 等 3 项 (+139/−0) | 菜单使用本地化命令，收集标签仍经 Browser 处理。 testSavesTheWindowTabsInOrderInTheChosenFolder |
| 47 | `1ebe54f6` | Split View: Arc layouts, whole-split drops, and a split pinned as one square (#2183) | 适配 | Split.swift、PaneStage.swift 等 12 项 (+1795/−283) | 将分屏形状随首个固定标签保存，恢复时按组取回。 testAPairCarriedOntoTheGridIsPinnedWholeAsOneSquare |
| 48 | `68dc3533` | ⌘T opens after current too: an off-by-default line under New tab position (idea 883) | 移植 | Browser.swift、SettingsIndex.swift 等 5 项 (+192/−7) | testOffByDefault |
| 49 | `f2b6077f` | Shield: YouTube's player asks for a video with no ad schedule, ending the black hold (#2028) | 移植 | YouTubeAds.swift (+287/−4) | testPlayerRequestAsksForTheVideoWithNoAds |
| 50 | `21b12293` | Split View drop code builds with Swift 6.3: no local `pair` hiding pair(of:browser:) (#2245) | 移植 | TabDrag.swift (+6/−4) | final class TabDrag: ObservableObject |
| 51 | `d620e191` | Pop-unders are refused wherever Block Ads and Trackers is on (#2025) (#2188) | 移植 | PopUnders.swift、PopupGesture.swift 等 3 项 (+305/−10) | testRelayReadsThePressAndItsLink |
| 52 | `fc43eb70` | An offscreen document keeps its extension's worker awake (#2169) (#2190) | 移植 | ExtensionOffscreen.swift (+244/−0) | extension_offscreen_awake.py |
| 53 | `affdc239` | Extensions: an empty reply from a lost worker is retried once it's back (#2230) | 移植 | ExtensionShims.swift (+189/−13) | empty-reply.js |
| 54 | `b02cb94e` | Tests: the probes find the browser's host as BrowserView, since #2005 (#2243) | 移植 | full_screen_reveal.py、split_controls.py (+2/−2) | full_screen_reveal.py、split_controls.py |
| 55 | `3a360fc9` | The page card's corners nest inside the window's (#2214) (#2234) | 移植 | Design.swift、WindowCorners.swift (+17/−4) | enum Metrics |
| 56 | `d9de04bb` | Preserve custom tab names when importing Arc spaces (#2235) | 移植 | ImportArc.swift、Browser.swift (+32/−15) | ImportFileTests.swift |
| 57 | `7eaae6c2` | Restore the arrow when the pointer leaves the New Tab field (#2233) | 移植 | Omnibox.swift (+58/−0) | testNewTabAddressFieldRestoresArrowOnExit |
| 58 | `e8032479` | Empty space: draw the blank New Tab during the swipe (#2222) (#2241) | 移植 | Spaces.swift、Browser.swift (+98/−8) | testAnEmptySpaceComesInOnTheBlankTabItOpensOn |
| 59 | `17e0ec46` | Clearing history empties Recently Closed for the same range (#749) (#2246) | 移植 | Browser.swift、Windows.swift (+197/−0) | testClearingAllHistoryEmptiesRecentlyClosed |
| 60 | `4aa1dd76` | Floating video: drag it across to a second display (#2247) | 移植 | Float.swift (+101/−0) | testPushingAtTheSideWithADisplayPastItGoesOver |
| 61 | `e448fb3d` | Landing #2230/#2233/#2234/#2235/#2241/#2247: CHANGELOG credits, the #2241 line; crossing's doc above it, resizeHandle's back on its own | 移植 | Float.swift (+10/−9) | final class Float |
| 62 | `b2b5677b` | Darken pages leaves Google's editors alone unless ⇧⌘D darkens them: Sheets took no edits darkened (#2196) | 移植 | Dusk.swift (+78/−4) | testGoogleEditorsLeftAlone |
| 63 | `66bf5139` | new_tab_keys_later.py: ⌘L on the new tab ⌘T just opened takes the keys too | 移植 | new_tab_keys_later.py (+11/−1) | new_tab_keys_later.py |
| 64 | `9c59017b` | Apple Passwords: say when Stay connected counts from the next Connect, and keep a kept pairing through a cancel during its pick-up (Security review) | 适配 | ApplePasswords.swift、ApplePasswordsSettings.swift (+149/−5) | 连接时长提示使用界面资源，取消续期保留配对。 testStayConnectedTurnedOnAfterPairingSaysSoAndConnectAgainKeepsIt |
| 65 | `8da44f5d` | Apple Passwords: a pick-up the keeper turns away is tried again, not forgotten (Security review) | 移植 | ApplePasswords.swift、AppleKeeper.swift (+62/−4) | testAPickUpTurnedAwayWhileTheLastSearchQuitsIsTriedAgain |
| 66 | `5aef0687` | Apple Passwords pick-up: turned off meanwhile pairs nothing, a timed-out connection is closed before asking again, a cancelled Connect waiting on it starts nothing (Security review) | 移植 | ApplePasswords.swift、AppleKeeper.swift (+160/−7) | testTurnedOffDuringThePickUpPairsNothing |
| 67 | `0c37c604` | CHANGELOG: Apple Passwords stays connected across a quick quit and relaunch | 移植 | CHANGELOG.md (+1/−0) | 核对 CHANGELOG.md 的最终文本。 |
| 68 | `8a2322de` | Field: Return on a grey ending goes to the row's own address; Shift-Return in the field over other apps | 移植 | Launcher.swift、History.swift 等 3 项 (+160/−3) | testFinishedFromAWwwVisitGoesToTheWww |
| 69 | `4e9c0855` | The window's slot takes the room offered: no lag as it zooms or grows into full screen (#2255) | 移植 | PaceFrames.swift、App.swift (+184/−3) | testTheBrowserFillsTheRoomAsTheWindowGrows |
| 70 | `e1ca2017` | An icon a page changes after loading stays on its own tab (#2211, #1533) | 移植 | Icons.swift、Tab.swift (+228/−9) | testATabKeepsTheIconItsOwnPageDrewWhenTheSiteChangesIcon |
| 71 | `eca5642f` | CHANGELOG: link #1533 | 移植 | CHANGELOG.md (+1/−1) | 核对 CHANGELOG.md 的最终文本。 |
| 72 | `4bf996c5` | Same tabs in every window › Move the page to the window you're using: one live page per tab, pins and peeks too, off by default | 适配 | Twins.swift、Browser.swift 等 22 项 (+1164/−54) | 通过 ID 索引查找待唤醒的分屏，保留外部显示判断。 testLivePagesIsALineOfSameTabsOffByDefault |
| 73 | `94384448` | Move the page to the window you're using: only between tabs of the same sign-ins; one CHANGELOG line | 移植 | Twins.swift (+4/−5) | extension Browser |
| 74 | `41728ef4` | Settings: name both destinations for links from other apps | 适配 | Settings.swift、SettingsIndex.swift (+55/−7) | 为外部链接的两个目标保留可搜索设置项。 testExternalLinkDestinationIsFindableWithOrWithoutSpaces |
| 75 | `97d1549d` | Settings in a tab keeps its place across a tab switch (reported by email) | 移植 | ScrollKept.swift、Settings.swift 等 3 项 (+264/−1) | testTheKeeperSaysWhereItWasAndGoesBackThere |
| 76 | `ede3e9ae` | A small window from another app leaves the browser's windows behind that app (idea 1834) | 移植 | StayBehind.swift、Links.swift (+123/−0) | testTheWindowToStayBehindIsTheAppsFrontPlainWindow |
| 77 | `0f5e14ff` | The field in the middle of the window keeps beside the column in a narrow window (#2254) | 移植 | Omnibox.swift、App.swift (+61/−2) | testFieldWidthFitsItsRoom |
| 78 | `37c52097` | Extensions: chrome.tabGroups names the group's own window, read from a tab in it: tabs.create({ windowId }) from a group found no window (#2256) | 移植 | ExtensionShims.swift (+108/−0) | testGetNamesTheGroupsOwnWindow |
| 79 | `80eb49b5` | Extensions: a group's window is only ever added: tabs that can't be had leave the group as the browser gave it (#2256) | 移植 | ExtensionShims.swift (+14/−2) | testTabsThatCantBeHadLeaveTheGroupAsGiven |
| 80 | `82952512` | CHANGELOG: tab groups name their own window (#2256) | 移植 | CHANGELOG.md (+1/−0) | 核对 CHANGELOG.md 的最终文本。 |
| 81 | `eaca05ab` | New Tab: renaming a site keeps its bookmark's exact address (#2289) | 移植 | Bench.swift、HomeTiles.swift (+153/−3) | BookmarkOutlineNamesTests.swift、home_bookmark_names.py |
| 82 | `aa43185a` | New Tab: a unit test for a name-only edit keeping the exact address (#2289) | 移植 | HomeTilesTests.swift (+26/−1) | testRenamingKeepsTheExactAddress |
| 83 | `da77edf2` | Reload Page reloads the tabs picked with Shift- or Command-click (#2282) | 移植 | TabBar.swift、Bench.swift 等 3 项 (+195/−22) | reload_selected.py |
| 84 | `7c3c64d2` | Reload: unit tests for what Reload Page reloads with tabs picked (#2282) | 移植 | ReloadSelectedTests.swift (+58/−1) | testNothingPickedIsTheTabInFront |
| 85 | `758750c1` | Reopen Closed Tab where there is no tab to right-click: the empty run after the tabs across the top gets a menu, the column's menu offers it too (#2293) | 适配 | ColumnMenu.swift、TabBar.swift 等 4 项 (+97/−10) | 顶栏和侧栏空白区的重新打开命令共享本地化标题。 ColumnMenuReopenTests.swift |
| 86 | `48fb6ac1` | Tabs: show a GitHub pull request's state beside its title, when turned on (#2291) | 适配 | PullRequestStatus.swift、Tab.swift 等 20 项 (+602/−23) | PR 状态要落在普通行、图标 pill 和分屏页各自的标题与无障碍值。本次回流保留各展示路径，并让状态与 AgentMark 共存。标题继续通过 fork 的 displayLabel 和 Language 处理本地化。 testOnlyGitHubPullRequestViewsShareAnIdentity |
| 87 | `0a9f26b9` | PR status icons: the four Octicons as Swift strings, not SwiftPM resources | 移植 | THIRD_PARTY_NOTICES.md、Octicons.swift 等 10 项 (+55/−44) | PullRequestStatusTests.swift |
| 88 | `be606749` | PR status icons: the switch is reread with the look and layout (FollowFileTests) | 移植 | FollowFileTests.swift (+2/−3) | FollowFileTests.swift |
| 89 | `e160f506` | A relay on this Mac for extension proxies, going out directly only (nothing uses it yet) (#1605) | 适配 | ExtensionProxy.swift (+727/−13) | 保留中继的认证、等待数量与静默超时限制，针对本机监听队列验证 150 个并发请求。 testRequestHeads |
| 90 | `56309add` | Space swipe: no one-frame dark flash as it lands on an empty tab (#2267) | 移植 | SplitView.swift (+29/−1) | testASinglePageKeepsItsFrameWhileTheTabAheadChanges |
| 91 | `49be8a5a` | Spaces: an optional snappier spring for click and key space switches (#2216) | 移植 | SpaceSwipe.swift、Spaces.swift 等 5 项 (+160/−4) | testOffByDefaultAndFindableInMotionSettings |
| 92 | `b4640ded` | Spaces: optional wrap at the ends, off unless turned on (#2271) | 移植 | SpaceSwipe.swift、Spaces.swift 等 9 项 (+239/−43) | testRingGapGoesTheShortWayWhenWrapping |
| 93 | `5d3d0944` | Toolbar: the Sidebar button stays while the sidebar is hidden, as Arc's | 移植 | Toolbar.swift、SettingsIndex.swift 等 3 项 (+26/−2) | testSidebarButtonStaysWhileFolded |
| 94 | `93f71d90` | Arc-style toolbar: Show Toolbar, site-only address, a toolbar per split page | 适配 | AddressLine.swift、Tab.swift 等 13 项 (+437/−33) | Arc toolbar 依赖每个 split pane 的独立工具栏和标题地址布局。本次回流保留 SplitControls 与每页工具栏，并接入 fork 的宽度测量、leading/doors 占位和 LanguageRoot 环境。 testOffByDefaultAndShowToolbarToggles |
| 95 | `a7f2af3a` | Spaces: sign a space in or out from its menu | 适配 | Spaces.swift、Little.swift 等 8 项 (+365/−16) | 空间菜单的登录状态沿用 Bench 的窗口入口。 space_sign_ins.py |
| 96 | `5281e754` | Video full screen: the chrome goes once WebKit's window has the page; Split View keeps the stage on the way out; Keep the window in use fronts the video | 移植 | PaneStage.swift、Stage.swift 等 4 项 (+89/−12) | testChoosingTheVideoTabWithKeepsWindowOnFrontsTheVideo |
| 97 | `2b159100` | Arc toolbar: the page's top edge is sampled only with Show only the site on; space button keeps its plain style unless Snappier space switches is on (#2250, #2265) | 移植 | Spaces.swift、Tab.swift (+14/−1) | struct SpaceButtons: View |
| 98 | `26ecd303` | History: File › Export History… saves a profile's history as Safari's history file (#2297) | 适配 | HistoryExport.swift、Settings.swift 等 6 项 (+270/−2) | 菜单按界面语言展示导出命令，Safari 文件格式保持不变。 testTheFileIsSafarisShapeWithOneEntryPerPage |
| 99 | `fde36f6e` | History export: a date out of reach is held at the edge, not an Int64 trap; one encoder; credit #2298 | 移植 | HistoryExport.swift (+20/−8) | testADateOutOfReachIsHeldAtTheEdgeNotATrap |
| 100 | `71fe2790` | History export: wait for a space's history to be read before saving it; a / or : in a profile's name never reads as a folder; test that names and passwords in addresses stay out (#2298) | 移植 | HistoryExport.swift、History.swift (+28/−1) | testANameAndPasswordInAnAddressNeverGoOut |
| 101 | `7211eee7` | WIP: one certificate question for a page's connections at once (#2054) | 移植 | TrustAnswers.swift、Dialogs.swift (+136/−4) | testConnectionsWaitingTakeTheOneAnswer |
| 102 | `5f7904c5` | CHANGELOG: one certificate question per page (#2054) | 移植 | CHANGELOG.md (+1/−0) | 核对 CHANGELOG.md 的最终文本。 |
| 103 | `5f7c61c9` | Certificate question: a page waits only on a question over its own tab, never one held for a tab behind (#2054) | 移植 | TrustAnswers.swift、Dialogs.swift (+72/−29) | testAPageNeverWaitsOnAQuestionHeldForAnotherTab |
| 104 | `02661ca5` | Extensions: an installed.json that doesn't read is set aside, never written over (idea 1967) | 移植 | Extensions.swift (+109/−3) | testUnreadableListIsSetAsideAndSurvivesTheNextSave |
| 105 | `6bed29eb` | A bench or agent tab is signed in as the window it opens in (#2276) | 移植 | Browser.swift、Bench.swift (+43/−3) | testABenchTabUsesItsWindowsProfileStore |
| 106 | `c8d0f9fb` | Open local Markdown files in a preview with an optional source editor (#2285) | 适配 | LocalMarkdownPreview.swift、MarkdownDocument.swift 等 17 项 (+2924/−65) | Markdown 编辑、预览与保存控件使用语言资源，保留原有解析路径。 testCancellingDocumentReviewKeepsGroupAndItsMembers |
| 107 | `9436dbc6` | Coding agents: several at once, each asked in turn, in its own tabs, with its own Stop | 适配 | AgentControl.swift、AgentBanner.swift 等 5 项 (+363/−117) | 多会话逐一询问，网络基准通过 asking 获取当前请求。 AgentCardTests.swift、agent_control.py |
| 108 | `a6941ba6` | Coding agents: at most 16 connections at once, the rest told busy | 移植 | AgentControl.swift (+12/−0) | final class AgentControl: ObservableObject |
| 109 | `793ec2c6` | Coding agents: the wide backlog for the agents' socket only, the keeper's stays 4; changelog credit | 移植 | AgentControl.swift (+9/−6) | final class AgentControl: ObservableObject |
| 110 | `13a35882` | Extensions: LastPass stays signed in, an empty id in runtime.connect is the extension's own (#1612) | 移植 | ExtensionShims.swift (+138/−2) | ExtensionPortTests.swift、extension_connect_empty_id.py |
| 111 | `a5f7c0c4` | Spaces: a + after the last space button makes a new space (#2305) | 适配 | Spaces.swift、SettingsIndex.swift (+56/−5) | 新增空间按钮与设置索引沿用空间文本资源。 testRoomForThePlusAfterTheSpaces |
| 112 | `ac2980a6` | Developer Tools: a page logging 1e20 no longer quits Search (#2301) | 移植 | DeveloperConsoleObjects.swift (+16/−1) | DevToolsFullTests.swift |
| 113 | `93cc0eb5` | Developer Tools: numbers past Int64 written with JavaScript's shortest digits | 移植 | DeveloperConsoleObjects.swift (+18/−1) | DevToolsFullTests.swift |
| 114 | `73512496` | Google Meet's mini window: a Back to tab button (#2302, fixes #2300) | 移植 | MeetPiP.swift (+225/−4) | testBackButtonChromeLayoutAndHoverReveal |
| 115 | `1f755f54` | Extensions: All sites collapses wildcard and all_urls site patterns (#2303, #2066) | 适配 | Extensions.swift、ExtensionSiteAccess.swift 等 3 项 (+275/−19) | 将通配模式折叠为全部站点，保留授权匹配边界。 testCoversIsSoundAcrossOtherSchemes |
| 116 | `0f3f3c91` | Search 1.0.27 | 移植 | WhatsNew.swift、package.json 等 3 项 (+64/−11) | enum WhatsNew |
| 117 | `dc204173` | Let ⌘W close grouped tabs in one press, off by default (#2315) | 移植 | Browser.swift、SettingsIndex.swift 等 5 项 (+458/−65) | testCommandWOnAGroupedTabPutsItAwayByDefaultAndClosesItWhenAsked |
| 118 | `a15f086a` | Offer Open Blank Tab first in the floating ⌘T menu (#2288) | 适配 | Browser.swift、Omnibox.swift 等 5 项 (+140/−27) | 浮动地址栏首项接入空白标签命令，保留搜索索引。 newtab_recent.py |
| 119 | `71b7c679` | Hide tab shortcut numbers during macOS screenshots (#2321) | 移植 | Shortcuts.swift (+26/−8) | SpaceShortcutHintTests.swift、TabShortcutHintTests.swift |
| 120 | `c89e19a8` | ⇧⌘B keeps the address typed in ⌘T's field; ⌘Return there opens the field as typed (#2210, #2308) | 移植 | Browser.swift (+111/−1) | testCommandReturnInTheFloatingFieldTakesTheFieldAsItIs |
| 121 | `1989a170` | Spaces: the + after the space buttons can be turned off (#2319, #2318) | 移植 | SettingsIndex.swift、Spaces.swift 等 4 项 (+27/−9) | SpaceButtonsDragTests.swift |
| 122 | `4b44ae20` | View: Clear Site Data and Reload…, always asks (#2270) | 移植 | SiteDataReload.swift、SessionCookies.swift 等 8 项 (+278/−2) | testDomainAndShortcut |
| 123 | `659f6d0c` | Open on macOS 14 again: build the window's view when it joins its window | 适配 | Windows.swift (+33/−1) | 沿用 fork 的 BrowserView(browser) 包装层，由窗口接入时构建视图。 |
| 124 | `4eea469a` | Search 1.0.28 | 移植 | WhatsNew.swift、VERSION (+46/−7) | enum WhatsNew |
| 125 | `e2b58943` | Print: leave the job to WebKit, no forced fit/left/frame (idea 1670) | 移植 | Browser.swift (+38/−4) | testJobKeepsTheSharedSettingsAndLeavesThemAlone |
| 126 | `258ef5bf` | Full screen: the menu bar's reveal pushes by what came down, with the buttons beside the tabs (#2135) | 适配 | FullScreenReveal.swift、FullScreenLights.swift 等 6 项 (+183/−29) | 全屏菜单栏显隐会改变窗口按钮与标签栏可见区域。本次回流保留 Side/TabBar 的 reveal 和标题栏拖动区测量，按实际窗口几何更新，避免 fork 的 pinned/leading 空间被上游常量覆盖。 testNothingFromABarInTheContent |
| 127 | `61acfeed` | Bookmarks bar under the tabs across the top again, not over them (#2325) | 移植 | App.swift (+185/−4) | testWithTheTabsAcrossTheTopTheBarIsUnderTheirStrip |
| 128 | `0cc294ca` | Copy Address copies the selected tabs, off unless turned on (#2337, #2338) | 移植 | Browser.swift、Prefs.swift 等 5 项 (+127/−10) | testCopySelectedTabAddressesIsFindableAndOptIn |
| 129 | `03f62f0c` | Profiles: Manage Profiles… in the profile menus, findable by delete or rename (#2403, #2404) | 适配 | Profiles.swift、Settings.swift 等 5 项 (+59/−6) | 档案菜单和设置检索使用同一管理入口。 testManageProfilesMenuOpensSpacesSettings |
| 130 | `24efc523` | Downloads card beside a button high in the window hangs from its top (#2359) | 适配 | DownloadsFloat.swift (+67/−14) | 下载浮层按按钮高度确定锚点，保留窗口内定位。 testTheFloatingCardHangsFromAButtonHighUp |
| 131 | `0130381c` | Pinned extensions wrap to a second row at the foot of a narrowed column (#2363) | 移植 | Extensions.swift、Side.swift (+39/−4) | testPinnedOnesWrapToASecondRowAtTheFoot |
| 132 | `5216f32a` | Link windows: a glass top line on macOS 26+, with Glass on (#2343) | 适配 | Little.swift、Settings.swift 等 3 项 (+136/−27) | 小窗口玻璃顶栏保留系统版本和外观开关条件。 |
| 133 | `3a9eb231` | Pin folders go five levels deep (#2370, #2388) | 移植 | PinFolders.swift、SettingsIndex.swift (+55/−29) | PinFolderColumnTests.swift、PinFoldersTests.swift |
| 134 | `4ce8a162` | Show Back/Forward History from a shortcut (#2369, #2389) | 移植 | TabBar.swift、Little.swift 等 5 项 (+223/−0) | testTheCommandsHaveNoKeyUntilOneIsGiven |
| 135 | `0038f4d1` | ⌘Z undoes a split and a divider drag (#2399) | 适配 | Browser.swift、MovePicked.swift 等 3 项 (+144/−29) | 分屏和拖动分隔线共用撤销路径，接入 fork 的布局恢复。 testAPairMadeFromTwoTabsUndoesWithOneCommandZ |
| 136 | `e13dc357` | Column: space out back, forward and reload, off by default (#2335, #2414) | 适配 | Side.swift、TabBar.swift 等 5 项 (+509/−9) | 测量分栏按钮间距时复用位图像素缓存，保留三列宽度断言。 testSpacedOutBackForwardAndReloadEachTakeAThirdOfTheirRow |
| 137 | `16cae9de` | Fresh start keeps tab groups in other windows (#2323, #2324) | 移植 | Windows.swift、Session.swift 等 3 项 (+476/−20) | fresh_window.py、fresh_window_matrix.py |
| 138 | `d8ba6172` | Tests: two window tests don't need the Dock out of the way (#2347) | 移植 | NoWindowsTests.swift、FullScreenTransitionTests.swift (+6/−1) | FullScreenTransitionTests.swift、NoWindowsTests.swift |
| 139 | `b3209e41` | Show only the site in the column: the words lean towards the window's middle only as far as the line has room (#2339) | 移植 | AddressLine.swift、Bench.swift (+102/−3) | address_placeholder.py |
| 140 | `c14642de` | Show only the site in the column: the site sits in the line's middle and stays there (#2339, #2394) | 移植 | AddressLine.swift、Side.swift (+18/−7) | address_placeholder.py |
| 141 | `af9b553c` | Settings: back within the 112-row budget (#2346) | 移植 | SettingsIndex.swift (+2/−2) | enum SettingsIndex |
| 142 | `47206c40` | Focus the address field whenever an empty tab comes to the front (#2252) | 移植 | Browser.swift、Omnibox.swift (+144/−4) | testBlankTabFocusAcrossNewTabAndTabSwitches |
| 143 | `74be4575` | DevTools: Performance history goes when the tools close (#2387) | 移植 | DeveloperPerformanceTrace.swift、DeveloperSessionModels.swift (+9/−14) | struct DeveloperPerformanceRecordings |
| 144 | `fd751e60` | Developer Tools Full: a source map past 32 bits is refused instead of stopping Search (#2405) | 适配 | DeveloperSourceMaps.swift、Package.swift (+78/−5) | 在原有 sourceLookup 上增加 32 位位置边界，单独运行 DevToolsFullUnitTests。 testColumnsThatAddUpPastIntAreRefused |
| 145 | `1b6632af` | Developer Tools Full: source maps load off the main thread (#2390, fixes #2391) | 适配 | DeveloperSourceMaps.swift、DeveloperResources.swift 等 4 项 (+286/−32) | 后台解析 sourcemap，保留源索引和排序。 testTheLongestStallWhileALargeMapLoads |
| 146 | `f9917721` | Find: skip text a page clips away for screen readers (#2361) | 移植 | PageFind.swift (+25/−0) | PageFindHarness.swift |
| 147 | `23a37ceb` | Find: center an off-screen match with a short scroll and a yellow bubble, opt-in (#2360) | 适配 | PageFind.swift、FindIndicator.swift 等 6 项 (+395/−27) | 合并平滑滚动和高亮缓存，在高亮所属的 Web.world 中验证关闭后计数归零。 testCenterFindMatchesSetting |
| 148 | `df72d12e` | Stop ⇧⌘T opening a new tab when history runs out (#2362, fixes #2365) | 适配 | App.swift、ColumnMenu.swift (+58/−2) | 按当前语言显示重新打开菜单。测试固定英文并在结束时恢复，验证历史用尽后不再创建标签。 testShiftCommandTRestoresHistoryAndStopsWhenEmpty |
| 149 | `d706e297` | Dialogs: an alert from a page behind no longer freezes a call in its process (#2406) | 移植 | Dialogs.swift (+198/−3) | testAlertInACallsProcessIsAnsweredAtOnce |
| 150 | `15f766f7` | Warn before downloading a file again (#2340, idea 512, #829) | 适配 | Browser.swift、Fetching.swift 等 7 项 (+411/−6) | 保留已预留路径和待确认下载，检查重复文件时排除当前任务。 testOneStillComingInIsFound |
| 151 | `c4f109a9` | Sleep: with the last window closed, tabs go to sleep one at a time (fixes #2355) | 移植 | Sleep.swift、Browser.swift (+102/−5) | testOneAtATimeAndASecondCallAddsNothingTwice |
| 152 | `38e96785` | CHANGELOG: name the sleep setting as Settings shows it | 移植 | CHANGELOG.md (+1/−1) | 核对 CHANGELOG.md 的最终文本。 |
| 153 | `bf9d5a56` | SleepShutOrderTests: the browser's own blank tab may be the one going first | 移植 | SleepShutOrderTests.swift (+4/−1) | SleepShutOrderTests.swift |
| 154 | `92ad80b1` | Tabs: the speaker is a corner on the mark, and a click on it mutes in place (#2425, #2427) | 适配 | TabBar.swift、Side.swift 等 4 项 (+455/−101) | 可点按扬声器与 tab 标记共享角落。本次回流让 CornerSpeaker 优先于 AgentMark，并在 SideIcons、TabBar 与固定预览中共享静音状态。相关 tooltip 使用双语资源键。 testAPressOnASpeakerLeavesTheGlanceUp |
| 155 | `27bd2d54` | A crashed page in a peek or a small window loads again, or offers Try again (#2386) | 移植 | Dialogs.swift、Peek.swift 等 3 项 (+183/−2) | testASmallWindowsPageComesBackAndThenSaysSo |
| 156 | `217dcd0e` | Darken pages: a site's first page in a peek or a small window too (#2368, #2423) | 移植 | Browser.swift、Bench.swift (+168/−2) | testThePeeksPageIsFoundAndLookedAfter |
| 157 | `e7b6bd6d` | Peek: each tab keeps its own peek, with Peek stays with its tab on (#2372) | 适配 | Peek.swift、Browser.swift 等 10 项 (+247/−72) | 按标签保存 Peek，沿用本地偏好与切换逻辑。 live_peek.py、peek_stays.py |
| 158 | `b1a13bb1` | Peek: a crashed page waiting on its tab loads again when it's back, not out of sight | 移植 | Dialogs.swift (+4/−3) | extension Browser |
| 159 | `58201290` | Extensions: keep the bench's `asked` list in test runs only (#2351) | 移植 | Extensions.swift (+9/−3) | final class Extensions: NSObject, ObservableObject |
| 160 | `78595a0a` | Crx: refuse a huge protobuf length instead of crashing (#2349) | 已有，补测试 | Crx.swift (+127/−1) | fork 已在读取长度前检查剩余字节和分组边界，保持 Crx.swift，补入上游回归用例。 testTheSignedPackagePasses |
| 161 | `93803c27` | An extension's download keeps its name across a redirect (#2352) | 移植 | Browser.swift (+49/−1) | testARedirectKeepsTheNameAskedFor |
| 162 | `d7149142` | The relay goes through an extension's HTTP or SOCKS5 proxy (nothing uses it yet) (#2342) | 移植 | ExtensionProxy.swift (+179/−31) | testNoSignInIsA407AndABlockedRouteIsA502 |
| 163 | `8945abe6` | Extensions: uBlock Origin Lite keeps its regex rules with a choice (a&#124;b) (#2426) | 移植 | ExtensionShims.swift (+222/−4) | extension_regex_supported.py |
| 164 | `7b501d40` | Extensions waking up no longer grow Search by gigabytes a day (#2066) (#2416) | 移植 | ExtensionShims.swift (+224/−2) | testAWorkerStartedAgainDoesNotSendAFrameFilesItsDocumentRan |
| 165 | `432a13d8` | Profiles in one window slide as in #2026 again; full screen is macOS's own way in and out again (#2374) | 移植 | FullScreenTransition.swift、SpaceSwipe.swift 等 5 项 (+228/−185) | testFullScreenIsLeftToMacOS |
| 166 | `8bb44200` | Open an installed extension from the address field by name (#2358) | 适配 | AddressCommands.swift、Browser.swift 等 3 项 (+44/−2) | 地址命令按扩展名称检索，保留已有匹配与排序接口。 testNoExtensionIsOfferedForAShortWordOrAnAddress |
| 167 | `01b4fd73` | Markdown links open in a read-only preview; Preview Markdown files on by default (#2408, #2407) | 移植 | RemoteMarkdown.swift、LocalMarkdownPreview.swift 等 7 项 (+273/−14) | testRemotePreviewRequiresASuccessfulMarkdownResponse |
| 168 | `92ff7486` | DevTools: an edited cookie isn't lost when the new one can't be saved (#2354) | 移植 | DeveloperApplication.swift (+4/−1) | enum DeveloperApplication |
| 169 | `dff80e5d` | CHANGELOG: credit #2354 | 移植 | CHANGELOG.md (+1/−0) | 核对 CHANGELOG.md 的最终文本。 |
| 170 | `16a54957` | A woken tab's sessionStorage script no longer outlives the tab (#2353) | 适配 | Tab.swift (+6/−2) | 带页面状态的脚本绕过 Armed 缓存和整组脚本复用。 |
| 171 | `11a9e75a` | CHANGELOG: credit #2353 | 移植 | CHANGELOG.md (+1/−0) | 核对 CHANGELOG.md 的最终文本。 |
| 172 | `7756f97b` | Clear History also removes a half-written `.writing` file (#2350) | 移植 | Store.swift (+46/−1) | testClearHistoryTakesAStrayLeftByACrash |
| 173 | `5869679f` | CHANGELOG: credit #2350 | 移植 | CHANGELOG.md (+1/−0) | 核对 CHANGELOG.md 的最终文本。 |
| 174 | `2d3e3ba8` | Export Spaces includes tabs from every window in the same space (#2411) | 移植 | SpacesExport.swift (+99/−12) | testExportIncludesBothWindowsInOneSpace |
| 175 | `fb09eebd` | CHANGELOG: credit #2411 | 移植 | CHANGELOG.md (+1/−0) | 核对 CHANGELOG.md 的最终文本。 |
| 176 | `94343454` | Export and import Search settings from a file (#2397) | 适配 | SettingsTransfer.swift、CustomFilters.swift 等 6 项 (+250/−7) | 在导入与导出面板使用双语文案，不改变 JSON 字段。 testSettingsFileRoundTrip |
| 177 | `440b8b15` | Settings import: the question names the protections the file turns off | 适配 | SettingsTransfer.swift (+36/−0) | 预览按被关闭的保护项展示本地化警告。 testProtectionsTheFileTurnsOffAreNamed |
| 178 | `37e950e3` | CHANGELOG: credit #2397 | 移植 | CHANGELOG.md (+1/−0) | 核对 CHANGELOG.md 的最终文本。 |
| 179 | `c14fdae2` | The accounts under a sign-in's name box narrow as you type (#2242) | 移植 | Forms.swift、Accounts.swift 等 8 项 (+560/−17) | testTypingNarrowsTheRows |
| 180 | `78a4dca8` | CHANGELOG: credit #2242 | 移植 | CHANGELOG.md (+1/−0) | 核对 CHANGELOG.md 的最终文本。 |
| 181 | `dc556320` | Apple Passwords: Open Passwords App under a sign-in box, as in Apple's extension (#2384) | 适配 | Accounts.swift、Browser.swift 等 5 项 (+339/−8) | 填充建议的密码应用入口沿用账户面板。 testOpenPasswordsAppAtTheFoot |
| 182 | `b24c4fea` | CHANGELOG: credit #2384 | 移植 | CHANGELOG.md (+1/−0) | 核对 CHANGELOG.md 的最终文本。 |
| 183 | `b600785b` | Offer to save new website logins to Apple Passwords (#2357) | 适配 | Browser.swift、ApplePasswords.swift 等 9 项 (+558/−40) | 保存登录信息的提示使用界面语言，保留原授权入口。 testSaveNewLoginPreflightsAndUsesTheOfficialSealedRequest |
| 184 | `00870648` | CHANGELOG: credit #2357 | 移植 | CHANGELOG.md (+1/−0) | 核对 CHANGELOG.md 的最终文本。 |
| 185 | `4488a7e1` | CHANGELOG: one Added section | 按最终版移植 | CHANGELOG.md (+0/−4) | 汇总重复条目、清理冲突或采用后续修订的更新说明。 |
| 186 | `ba27573a` | Floating video: keep the page hidden when it rewrites its root classes, as Discord does (#2379) | 移植 | Float.swift (+36/−0) | testPageRewritingItsRootClassStaysIsolated |
| 187 | `dd1bb911` | Reload ends a page process that stopped answering, as Safari does (#2419) | 移植 | Tab.swift (+143/−0) | testReloadOnAHungPageStartsANewProcess |
| 188 | `7478e9e4` | Small window over an app in full screen: made active, it moves to the desktop on screen instead of switching desktops | 移植 | Little.swift (+33/−2) | testMadeActiveItMovesToTheDesktopOnScreenRatherThanSwitching |
| 189 | `727e9555` | Closing a small window hands the front back to the app the link came from | 移植 | Little.swift、StayBehind.swift (+125/−2) | testClosingHandsTheFrontBackToTheAppItCameOver |
| 190 | `c5e7f572` | Bookmarks bar under the address row again with the column hidden, not over the page's top (1.0.27) | 移植 | BookmarksBarUnderStripTests.swift (+65/−5) | testUnderTheAddressRowWithTheColumnHidden |
| 191 | `4d9bc38c` | Bookmarks bar under the tabs across the top again, not over them (#2325) | 移植 | App.swift (+184/−4) | testWithTheTabsAcrossTheTopTheBarIsUnderTheirStrip |
| 192 | `cc9dd4e6` | Show only the site in the column: the words lean towards the window's middle only as far as the line has room (#2339) | 适配 | AddressLine.swift、Bench.swift (+102/−3) | 窄栏站点名称按剩余宽度定位，继续用位图像素断言。 address_placeholder.py |
| 193 | `d7202459` | Show only the site in the column: the site sits in the line's middle and stays there (#2339, #2394) | 移植 | AddressLine.swift、Side.swift (+17/−7) | address_placeholder.py |
| 194 | `3733ccb7` | Settings: back within the 112-row budget (#2346) | 移植 | SettingsIndex.swift (+2/−2) | enum SettingsIndex |
| 195 | `20f73017` | Search 1.0.29 | 移植 | WhatsNew.swift、VERSION (+37/−1) | enum WhatsNew |
| 196 | `c629f9d0` | Merge Search 1.0.29 into main | 适配 | WhatsNew.swift、VERSION (+37/−3) | 按第一父提交核对合并后的版本号、更新说明和 WhatsNew，沿用 fork 的语言资源。 |
| 197 | `dc250e8b` | Extensions: complete OAuth sign-in from embedded panels (#2336) | 适配 | ExtensionShims.swift、ExtensionFetch.swift 等 3 项 (+1343/−80) | 嵌入面板沿用 framed storage 与端口转发，按 profile 选择请求会话。 testEmbeddedXHRSchemesAndDowngrades |
| 198 | `98fdcb0f` | Changelog: credit #2336 with its test commands | 移植 | CHANGELOG.md (+1/−1) | 核对 CHANGELOG.md 的最终文本。 |
| 199 | `d5e44bc9` | Offer verification codes from Messages at the focused field (#2409) | 移植 | Forms.swift、Tab.swift 等 10 项 (+710/−18) | testContinuingPastAWarningDoesNotAuthorizeAMessageCode |
| 200 | `5751fecb` | CHANGELOG: credit #2409 | 移植 | CHANGELOG.md (+1/−1) | 核对 CHANGELOG.md 的最终文本。 |
| 201 | `905d98ac` | Codes from Messages: off unless turned on | 移植 | Prefs.swift、README.md (+6/−4) | testMessageCodesDefaultOffAndRememberAnExplicitChoice |
| 202 | `34d47206` | Spaces: shared sign-ins across spaces (#2383) | 适配 | SharedSignIns.swift、SharedSignInsSettings.swift 等 10 项 (+1707/−27) | 会话载入与恢复均等待共享登录的 Cookie 准备完成。 testForgettingOneSiteLeavesTheRestOfTheSavedSessionCookies |
| 203 | `fc632b6d` | Resolve CHANGELOG | 按最终版移植 | CHANGELOG.md (+3/−2) | 汇总重复条目、清理冲突或采用后续修订的更新说明。 |
| 204 | `020c099b` | Keep the Settings row cap at 112: the shared sign-ins entry adds no drawn row | 适配 | SettingsIndexTests.swift (+1/−3) | 保留 112 行基准，加上 fork 专属设置的既有增量。 SettingsIndexTests.swift |
| 205 | `24e766db` | Shared sign-ins: no rail page, bounded first-load wait, sign-outs stay | 移植 | SharedSignIns.swift、Settings.swift 等 3 项 (+101/−31) | testASignOutWhileASpaceWasClosedStaysASignOut |
| 206 | `c48b40ac` | CHANGELOG: one line for shared sign-ins | 按最终版移植 | CHANGELOG.md (+0/−1) | 汇总重复条目、清理冲突或采用后续修订的更新说明。 |
| 207 | `e023597e` | CHANGELOG: drop leftover conflict markers | 按最终版移植 | CHANGELOG.md (+0/−3) | 汇总重复条目、清理冲突或采用后续修订的更新说明。 |
| 208 | `408c7efd` | README: refresh sizes, shortcuts, windows, Split View, updates and the bench example (#2434, closes #2433) | 移植 | README.md (+24/−22) | 核对 README.md 的最终文本。 |
| 209 | `85239790` | README: Homebrew install from homebrew/cask, search-browser (#2480, closes #2446) | 移植 | README.md (+3/−1) | 核对 README.md 的最终文本。 |
| 210 | `0e7404cc` | Document how Auto proxy discovery can delay new and waking tabs (#2441) | 移植 | CONTRIBUTING.md、README.md (+12/−0) | 核对 CONTRIBUTING.md 的最终文本。 |
| 211 | `7e6dd4b9` | Docs: locale-neutral Apple link for proxy settings | 移植 | CONTRIBUTING.md (+1/−1) | 核对 CONTRIBUTING.md 的最终文本。 |
| 212 | `3dbdf897` | Bookmark list: ⌘-click opens in a new tab and keeps the list open (#2435) | 移植 | Bookmarks.swift (+5/−3) | BookmarkMenuEverywhereTests.swift |
| 213 | `e0cd8db1` | Spaces: the + for a new space at the foot's far corner (#2450) | 移植 | Side.swift、Spaces.swift (+19/−4) | private struct SideFoot: View |
| 214 | `e209b070` | ⌘T takes a minimised window out of the Dock (#2492) | 移植 | Browser.swift、BenchSeams.swift (+69/−1) | new_tab_minimised.py |
| 215 | `5f0558cc` | Optional group colour below the last tab of a sidebar group (#2490) | 适配 | Side.swift、Prefs.swift 等 5 项 (+107/−12) | 侧栏组末尾的颜色标记由独立偏好控制。 testGroupColourBelowTheLastTabIsOptIn |
| 216 | `ae79b958` | Folded column stays out while a menu or site card from it is open (#2455) | 移植 | Fold.swift、SiteCard.swift (+91/−5) | testMenusOpenAndCloseInTurn |
| 217 | `fec3329f` | Side: keep buttonsShown's comment on buttonsShown (#2450 follow-up) | 适配 | Side.swift (+5/−5) | 仅移动 buttonsShown 的说明，沿用最终侧栏布局。 |
| 218 | `58c09964` | Drag the address out of the address bar as a .webloc (#2466) | 移植 | Browser.swift、AddressLine.swift (+114/−1) | testAWebPageCarriesItsLinkAndAWeblocNamedAfterThePage |
| 219 | `1432795b` | Pin folders: Move Folder to Space (#2438) | 适配 | Browser.swift、PinFolders.swift 等 5 项 (+249/−16) | 将固定文件夹移至指定空间时保留本地菜单入口。 testCarryingAFolderTakesWhatIsSetInItToTheTopOfTheOtherSpace |
| 220 | `07d7b209` | Show where tabs and pin folders will land while dragging (#2401) | 适配 | Side.swift、TabBar.swift 等 6 项 (+569/−160) | 拖动插入线覆盖顶栏和侧栏两套布局。本次回流用 GroupDropFrames/RowDropLayout 读取实际绘制坐标，并保留 fork 的 StripPlan、ColumnPlan 与 GroupWindow，不以未绘制的 tabs 顺序猜落点。 testSidebarDragReordersWithGroupsOff |
| 221 | `b17732ff` | FollowFileTests: the group colour line is read again (#2490 follow-up) | 移植 | FollowFileTests.swift (+1/−1) | FollowFileTests.swift |
| 222 | `19f9cd84` | A PDF opened in a tab behind fits the window (#2488) | 移植 | Tab.swift (+109/−1) | testANewTabsPageStartsAtTheLastPageSize |
| 223 | `800c5139` | Tests: Back and Forward moved to ⌥⌘← and ⌥⌘→ go back and forward | 移植 | rebound_arrow_keys.py (+66/−0) | rebound_arrow_keys.py |
| 224 | `c4e8337b` | Peek: a new window from a peek opens as another peek over it (#2326) | 移植 | Peek.swift、Browser.swift 等 9 项 (+492/−140) | testATargetBlankClickInAPeekStacksAnotherOverIt |
| 225 | `af76318f` | Back from a video's full screen, the column keeps the tab in front in sight (#2485) | 移植 | Side.swift (+15/−1) | column_scroll.py |
| 226 | `a7602427` | Swipe: keep a gesture's edge boxes for its own check only (#2476) | 移植 | Swipe.swift (+54/−9) | swipe_targets.js |
| 227 | `16b8f64e` | Drafts: hold edited fields weakly, so a replaced view can go (#2472) | 移植 | PageDrafts.swift (+48/−5) | testReplacingAnEditorKeepsOnlyTheCurrentDraft |
| 228 | `0c5d9667` | Tab switcher: picture the tabs left one at a time, the ten kept only (#2471) | 适配 | TabSwitcher.swift、Browser.swift 等 4 项 (+160/−28) | 切换器只为保留的十项依次生成缩略图。 testBurstOnlyPicturesTheLastTenOneAtATime |
| 229 | `f27f1171` | Smart zoom eases in and out (#2468) | 移植 | Tab.swift (+200/−11) | testTheSameColumnInBothDirections |
| 230 | `c0ab1b2e` | Player row waits while a video floats out (#2456) | 移植 | Browser.swift、Player.swift (+104/−9) | testTwoRequestsForOneTabHoldItsRowUntilBothAnswer |
| 231 | `f761c205` | Right-click: Disable Picture in Picture on This Site (#2495) | 移植 | Float.swift、Tab.swift 等 5 项 (+551/−14) | testTogglesThisSiteOnlyAndBack |
| 232 | `fd52261b` | Smooth mouse wheel in Settings too (#2439) | 移植 | ScrollKept.swift、WheelGlide.swift 等 3 项 (+24/−5) | final class ScrollKeeper: NSView |
| 233 | `c06a0818` | Settings wheel glide: one monitor however often the view joins a window | 移植 | ScrollKept.swift (+1/−0) | final class ScrollKeeper: NSView |
| 234 | `44bf1ef5` | Themes: the blank tab's field position, size and transparency (#2436, closes #2398) | 适配 | Omnibox.swift、ThemesPage.swift 等 6 项 (+202/−42) | 空白页输入框预览新增位置、尺寸、透明度控制。本次回流保留 HomeTuning 和设计系统样式，新控件与 help 使用双语文案键。 testOlderTuningKeepsTheUsualField |
| 235 | `cbe0620b` | Full screen, buttons beside the tabs: the menu bar comes down alone (#2430, closes #2429 #2166) | 移植 | FullScreenLights.swift、FullScreenReveal.swift 等 8 项 (+247/−42) | testHoverShowsCloseAndExitFullScreenGlyphsWithoutInterceptingClicks |
| 236 | `51318b0f` | Liquid Glass tab: move the panes in Core Animation, not by SwiftUI layout (#2469) | 适配 | LiquidTab.swift、Side.swift 等 3 项 (+326/−147) | Liquid Glass tab pane 需在 Core Animation 中移动，避免 SwiftUI 重排。本次回流保留 liveLens 接入，并在溢出或拖动时不固定 runWidth，继续沿用 fork 的虚拟 StripWindow。 testScrollSpaceAndReducedMotionLandImmediately |
| 237 | `d2161bd5` | Tabs, spaces, windows and look fixes from the 15 Dec triage | 移植 | WheelZoom.swift、TabBar.swift 等 15 项 (+296/−21) | testASpacesLastEmptyTabStaysWhileOtherSpacesShow |
| 238 | `5a616811` | Pages can use speech recognition: Google's voice search (#2486) | 移植 | build.sh (+23/−0) | testThePlistHasTheSpeechRecognitionSentence |
| 239 | `9a62ff8d` | CHANGELOG: speech recognition for pages (#2486) | 移植 | CHANGELOG.md (+1/−0) | 核对 CHANGELOG.md 的最终文本。 |
| 240 | `ac8422a5` | Import bookmarks from Brave's encrypted EncryptedBookmarks2 file (#2440) | 适配 | Import.swift、ImportPanel.swift (+84/−20) | 保留 Brave 导入路径，选择与导入提示走语言资源。 testEncryptedChromiumBookmarksTakePrecedenceOverPlainFile |
| 241 | `d065724e` | CHANGELOG: #2440 says when the keychain is asked, credit | 移植 | CHANGELOG.md (+1/−1) | 核对 CHANGELOG.md 的最终文本。 |
| 242 | `a39b0747` | Extensions: page-world scripts get requestIdleCallback (#2442) (#2443) | 适配 | ExtensionShims.swift (+109/−2) | 页面脚本添加 idle 回调，沿用已有脚本生成路径。 extension_page_idle.py |
| 243 | `863013f7` | CHANGELOG: credit #2443 | 移植 | CHANGELOG.md (+1/−1) | 核对 CHANGELOG.md 的最终文本。 |
| 244 | `b60589e6` | Honor local resource redirects for fetch and XMLHttpRequest in Shield (#2473) | 适配 | FilterResponses.swift、FilterRules.swift 等 5 项 (+568/−21) | 将响应规则与紧凑规则一起编译、保存和恢复，按页面注入响应脚本。保留禁用本地 CDN 替换的决定。 testOnlySupportedScopedRulesQualify |
| 245 | `fa188e74` | CHANGELOG: credit #2473 | 移植 | CHANGELOG.md (+1/−1) | 核对 CHANGELOG.md 的最终文本。 |
| 246 | `9cc1376d` | Extensions: let each profile keep its own extensions and data (#1223) (#2461) | 适配 | Extensions.swift、ExtensionShims.swift 等 39 项 (+930/−454) | 扩展按 profile 隔离后，tab/peek 行仍须跟随各自 Browser。本次回流保留窗口和 Peek 的 owner/browser 关系，没有把 UI 状态改成全局单例数据。 ExtensionSiteGrantTests.swift、profile_extensions.py 等 3 项 |
| 247 | `d42ed939` | CHANGELOG: credit #2461 | 按最终版移植 | CHANGELOG.md (+1/−1) | 汇总重复条目、清理冲突或采用后续修订的更新说明。 |
| 248 | `4ee48579` | Separate extensions: no fallback to Personal's grants, a window with none open still opens | 移植 | Extensions.swift、ExtensionShims.swift (+8/−2) | extension Extensions: WKWebExtensionControllerDelegate |
| 249 | `7919f9b7` | CHANGELOG: #2461 names its tests | 按最终版移植 | CHANGELOG.md (+1/−1) | 汇总重复条目、清理冲突或采用后续修订的更新说明。 |
| 250 | `c9f8670a` | Fix YouTube load times, background playlist autoplay, and homepage consent flash (#2481) | 移植 | YouTubeAds.swift、Store.swift 等 7 项 (+316/−36) | testBareYouTubeCanonicalizesToWww |
| 251 | `56e99728` | CHANGELOG: credit #2481 | 移植 | CHANGELOG.md (+1/−1) | 核对 CHANGELOG.md 的最终文本。 |
| 252 | `d4aecb71` | YouTube fix (#2481): leave typed bare domains as they were | 适配 | Browser.swift、Launcher.swift (+1/−19) | 移除裸域名特殊跳转及其断言，保留地址栏原有域名处理。 FieldFinishTests.swift |
| 253 | `30cec8c7` | Show validated international domains in address fields (#2464) | 适配 | InternationalDomain.swift、Address.swift 等 8 项 (+340/−22) | 国际化域名使用经过验证的显示名并核对回转 URL，普通地址保留快速路径。 testFloatingAddressDisplaysUnicodeAndCopiesTheFullURL |
| 254 | `85227feb` | International domains: also require Search's own script list (#2464 follow-up) | 移植 | InternationalDomain.swift、AtRest.swift (+79/−63) | testInternationalAddressDisplaysWithoutChangingTheDestination |
| 255 | `3a870115` | International domains (#2464): the address line reads left to right; look-alike tests | 移植 | AddressLine.swift (+24/−1) | testLookAlikeInternationalNamesStayPunycode |
| 256 | `66d204e6` | The column of icons shows a waiting update as a tile; back, forward and reload in the narrowed strip, off unless turned on | 适配 | UpdateNotice.swift、Side.swift 等 5 项 (+200/−20) | 窄栏导航与更新提示保留初始开关和本地设置索引。 testBackForwardAndReloadInTheStripIsASwitch |
| 257 | `30a73ef7` | Tabs across the top: no vertical give toward a side with no space | 移植 | Bench.swift、SpaceSwipe.swift (+198/−1) | testTheBarGivesNothingWhereThereIsNoSpace |
| 258 | `f1ac87d3` | UpdateNoticeTests: the icon column's tile compared at the foot only, so a world left by IconColumnTests doesn't fail it | 移植 | UpdateNoticeTests.swift (+6/−1) | UpdateNoticeTests.swift |
| 259 | `55da1a54` | Extensions: a content script's connection stays with its own page, so wallets connect (MetaMask -32002) | 移植 | ExtensionShims.swift、ExtensionWorkerRecovery.swift (+274/−6) | testContentScriptPortsAreKeyedSoCrossedPortsHearOnlyTheirOwn |
| 260 | `5a5163e8` | Sleeping tabs: a draft inside an open shadow root keeps the tab awake (#2503) | 移植 | PageDrafts.swift (+43/−2) | testDraftInsideAnOpenShadowRoot |
| 261 | `449dec36` | Sleeping tabs: an editor a page takes out and puts back keeps its draft counted (#2508) | 移植 | PageDrafts.swift (+60/−7) | testReattachingAnEditedFieldRestoresDraftProtection |
| 262 | `d6bebe68` | Find on Page tests: fixtures load with no base address, so they stay out of History (#2514) | 适配 | FindStageTests.swift (+3/−3) | 页面保持无基址。用注册高亮的脚本环境核对清理前后的数量，保留真实点击和页面未收到点击的断言。 FindStageTests.swift |
| 263 | `537f30ff` | History: clearing a time range publishes once (#2512) | 适配 | History.swift (+31/−2) | 批量清理同时更新 hostCounts、搜索索引及文字权重。 testRangeDeletionPublishesOnceAndKeepsOlderPagesOnTheSameHost |
| 264 | `3fea68f9` | Tab switcher: stop choosing cards once the grid is full (#2513) | 移植 | TabSwitcher.swift (+27/−3) | testTenDistinctCardsRespectBackAndBehindPreference |
| 265 | `c5c5537e` | Sleep: restore negative scroll offsets in reversed and right-to-left panels (#2511) | 移植 | Sleep.swift (+72/−2) | testSignedOffsetsWaitForThePanelToGrow |
| 266 | `39dfd15f` | Dark pages: a returning shadow host is coloured again (#2515) | 移植 | DuskColours.swift (+41/−8) | DuskHarness.swift |
| 267 | `7ae04f94` | Open on macOS 15.0 again: every macOS before 26 makes the scene's view as it joins its window | 适配 | Windows.swift (+4/−2) | macOS 15 场景视图也需延迟挂载兼容。本次回流沿用 WindowSlot 延迟分支，ContentView 由 LanguageRoot 进入 BrowserView，避免裸 ContentView 传给已包装的 hosting 入口。 |
| 268 | `e406fb69` | Find: a frame Search can't read hands an empty search to WebKit's find | 移植 | PageFind.swift (+46/−4) | PageFindHarness.swift |
| 269 | `9d714f21` | CHANGELOG: macOS 15.0 launch, find in sealed frames | 移植 | CHANGELOG.md (+2/−0) | 核对 CHANGELOG.md 的最终文本。 |
| 270 | `9bddfaa3` | Triage 15 Dec evening: Go to an address selected on a link (#2532), ⌘F in the Web Inspector (#2519), no space name in the private window (#2533), resting circles by the screen's pointer (#2484) | 移植 | Stage.swift、GoToSelection.swift 等 6 项 (+152/−10) | testTheInspectorsOwnViewAndWhatIsInIt |
| 271 | `32620674` | Pinned squares: optional size and corner shape (#2526) | 移植 | Prefs.swift、Side.swift 等 6 项 (+179/−20) | testDefaultsMatchToday |
| 272 | `b081ac5c` | Listed pins as tiles, off unless turned on (#2530) | 移植 | Side.swift、Prefs.swift 等 4 项 (+199/−20) | testOffByDefault |
| 273 | `6ada98f7` | Downloads: speed and a remembered folder, off unless turned on; light frames darkened with their page (#2534) | 适配 | Fetching.swift、Prefs.swift 等 7 项 (+237/−22) | 为下载目录选择传入当前下载，重名检测排除自身。 testDownloadSpeedUsesRecentBytesEvenWhenSizeIsUnknown |
| 274 | `b5f6dbed` | Show the passkey first and omit the matching password row (#2500) | 移植 | Accounts.swift、Bench.swift 等 3 项 (+112/−28) | testOfferedPasskeysLeadAndReplaceOnlyTheirOwnPasswords |
| 275 | `9e29c648` | Update saved login order only after a successful fill (#2504) | 移植 | Browser.swift、Vault.swift (+45/−10) | accounts_beyond_five.py |
| 276 | `8f9e9f9f` | Reuse the password field check when filtering sign-in suggestions (#2505) | 移植 | Forms.swift (+24/−4) | testUsernameFocusScansForPasswordsOnce |
| 277 | `8dace545` | Keep account suggestions when revealing a password (#2501) | 移植 | Forms.swift (+42/−3) | testRevealingAPasswordKeepsOnlyItsSuggestionsUntilBlur |
| 278 | `6b354237` | Release detached password and verification fields after a page replaces a sign-in (#2506) | 移植 | Forms.swift (+71/−12) | testRemovingAFocusedFormDismissesItsSuggestions |
| 279 | `166a1b28` | Allow YouTube ad_status.js check in embedded player frames (#2520) | 移植 | YouTubeAds.swift (+47/−4) | testAdStatusExceptionMatchesYouTubeFramesIncludingEmbeds |
| 280 | `a3973512` | Keep sleeping tabs’ session storage and scroll positions across windows (#2510) | 移植 | Sleep.swift、Tab.swift (+70/−27) | testSleepInAnotherWindowPreservesStorageAndInnerScroll |
| 281 | `09cc6b2d` | Add YouTube Skip Ad to floating video (#2458) | 移植 | YouTubePiPSkip.swift、Float.swift 等 6 项 (+267/−24) | testYouTubeSkipAdIsFindableAndOptIn |
| 282 | `3811e146` | Extensions' fixed proxies are followed (#2445) | 适配 | Proxy.swift、ExtensionProxy.swift 等 14 项 (+493/−104) | 按所属 profile 复用代理会话，保留请求路由器和重定向复核。 testFixedServersIsKeptWhenSetNowThatSearchRoutesIt |
| 283 | `221f3e74` | YouTube ad_status.js exception: host only, no user info before it (#2520 review) | 移植 | YouTubeAds.swift (+12/−2) | YouTubeAdsTests.swift |
| 284 | `c0bb5928` | A sleeping tab moved to another space's sign-ins keeps nothing of the old (#2510 review) | 移植 | Tab.swift (+20/−0) | testMovedToAnotherSpacesSignInsKeepsNothingOfTheOld |
| 285 | `3291273d` | Test: a deleted profile's proxy relay stops (#2445 review) | 移植 | ProxyTests.swift (+19/−0) | testADeletedProfilesRelayStops |
| 286 | `3cdf3256` | Pinned folders: the tab group colour picker, rows tinted (#2531) | 适配 | PinFolderViews.swift、Side.swift 等 10 项 (+215/−21) | 固定文件夹与标签组共享配色选择入口。 testFolderColorAndNoneFollowWithoutChangingTheOtherMacsFold |
| 287 | `c9aef577` | Pinned folders: a synced or imported folder colour that doesn't read is None, never the folder or the file | 移植 | SpacesExport.swift、SyncMerge.swift (+49/−0) | testAFolderColorThatDoesntReadLeavesTheFileReadable |
| 288 | `9de0b6f6` | Settings: Separate extensions by profile as a line under Profiles (#2516) | 移植 | SettingsIndex.swift、Settings.swift 等 3 项 (+51/−9) | testProfileExtensionsShareTheProfilesRowWithoutReplacingNewProfile |
| 289 | `431f5363` | Offer and fill passwords inside same-site HTTPS sign-in frames (#2523) | 移植 | Forms.swift、Tab.swift 等 3 项 (+472/−63) | testSameSiteFrameAllowsAppleSignInIframesAndBlocksAttacks |
| 290 | `69b82b0d` | Same-site sign-in frames: look accounts up by the frame's own host (#2523 review) | 移植 | Browser.swift、Forms.swift (+31/−2) | testAccountsAreLookedUpByTheSignInFramesOwnHost |
| 291 | `67cc1363` | CHANGELOG: same-site sign-in frames use the frame's own host | 移植 | CHANGELOG.md (+1/−1) | 核对 CHANGELOG.md 的最终文本。 |
| 292 | `f37f3d72` | Kept-awake tabs: a ring of the icon's colours on rows and pins, off unless turned on (#2453) | 移植 | Side.swift、SettingsIndex.swift 等 4 项 (+434/−5) | testTheRingLeavesTheMiddle |
| 293 | `fcd8de1c` | Icons only: the opened icons as one pill per tab, off unless turned on (#2483) | 适配 | SideIcons.swift、Side.swift 等 5 项 (+302/−34) | icons-only pill 是独立的 Sidebar 模式。本次回流保留 IconTile/SideIcons 的布局，并用现有 GroupDropFrames 与关闭按钮逻辑承接拖动和关闭。 FollowFileTests.swift、icons_open.py |
| 294 | `c273d436` | Icons only: with the pills off, the opened title lights on its own hover only, as before (#2483) | 移植 | SideIcons.swift (+7/−4) | struct IconTileRow&lt;Content: View&gt;: View |
| 295 | `408f6139` | Column drag: the ghost shows where a tab will land, the whole way (#2499) | 移植 | Side.swift、PinDrop.swift 等 3 项 (+96/−11) | testLooseInsertionAndSlotAreInverses |
| 296 | `224f579f` | Test: Reopen Closed Tab with no history does nothing (#2556) | 适配 | ColumnMenuReopenTests.swift (+9/−5) | 明确英文菜单预期所需的语言，退出用例后恢复原语言。 testReopenWithNoHistoryDoesNothingThenNamesTheBulkClose |
| 297 | `d75358f3` | Test: sidebar door identity checked apart from entering full screen (#2586) | 移植 | NarrowColumnTests.swift (+14/−8) | testTurningOnEvenSpacingKeepsTheSameDoors |
| 298 | `702a1a92` | Archived Tabs: reuse the saved order, skip matching until a word is typed (#2557) | 适配 | Archive.swift (+20/−1) | 空查询复用归档顺序，有查询时再匹配。 testListingExpiresOnlyTheTailEvenWithoutSearchWords |
| 299 | `82cb7f96` | New tab: stop reading Home once the tiles or grid are full (#2558) | 移植 | Bookmarks.swift、HomeTiles.swift (+30/−3) | testHomeStopsAfterEnoughAcceptedSites |
| 300 | `7cbf04e0` | Address field typos: only the reachable edit-distance band (#2566) | 适配 | Fuzzy.swift (+19/−2) | 限制 Damerau-Levenshtein 计算范围，保留单次编辑快速路径。 testSlipsAtTheEdgesOfTheDistanceBand |
| 301 | `250f536c` | Address field typos: count letters, not bytes, in non-ASCII words (#2562) | 适配 | Fuzzy.swift、History.swift 等 3 项 (+50/−9) | 非 ASCII 输入按字符计算距离，同时保留 ASCII 字节匹配接口。 testTypoLimitsAndSwapsCountLettersAcrossScripts |
| 302 | `aca511fe` | Tab switcher: a closed background tab's preview goes at once (#2563) | 移植 | TabSwitcher.swift、Tab.swift (+53/−0) | testClosingABackgroundTabDropsItsPictureWithoutAnotherSwitch |
| 303 | `ab1218dd` | Settings: a closed Settings tab forgets its search, sections and scroll (#2564) | 移植 | Browser.swift、Tab.swift (+40/−0) | testClosingSettingsForgetsOnlyThatTabsState |
| 304 | `d8f353f4` | Downloads: a deleted profile's button state goes with it (#2565) | 移植 | Fetching.swift、Loot.swift 等 3 项 (+31/−3) | testDeletingAProfileReleasesOnlyItsButtonEvenAfterALateLookup |
| 305 | `e76c1bad` | Spaces: deleting a space drops its swipe preview (#2588) | 移植 | Spaces.swift (+23/−0) | testForgettingASpaceDiscardsOnlyItsUnclaimedPreview |
| 306 | `c0eb4bd9` | Icons only: the dragged space's name shows beside the column (#2589) | 移植 | Spaces.swift、Side.swift (+71/−14) | testCarriedNameClearsTheIconStripOnEitherSide |
| 307 | `3c5b603a` | Spaces: dragging along a squeezed row uses the drawn widths (#2591) | 移植 | Spaces.swift (+28/−1) | testSqueezedButtonsUseTheirDrawnCentresInBothDirections |
| 308 | `ced85d2d` | Toolbar colour: wait for the page to draw, retry when it comes back (#2590) | 移植 | Tab.swift、Toolbar.swift (+83/−19) | testBackgroundPageGetsItsHeaderColourWhenAttached |
| 309 | `02c30575` | Sidebar edge gives the arrow back; bookmark icons draw as they arrive | 移植 | Design.swift、Icons.swift 等 3 项 (+123/−2) | testAnArrivingIconIsAnnounced |
| 310 | `db7a8d7a` | Peek at a link on Middle-click, and ⌘1–9 always stay on the tab, off unless chosen (#2613, #2604) | 移植 | Browser.swift、Prefs.swift 等 4 项 (+128/−8) | testNumberStaysWhenTurnedOn |
| 311 | `6c54f5f5` | Web Inspector: a side-docked inspector fills the stage height (#2581) | 移植 | Stage.swift (+121/−0) | testSideDockedInspectorFillsTheStageHeight |
| 312 | `462046b1` | Count each site once when ranking search shortcuts (#2594) | 适配 | History.swift、SiteSearch.swift (+40/−1) | 按站点去重后再参与快捷搜索排名，保留 fork 的搜索索引。 testTwoShortcutsToOneSiteDoNotDoubleItsVisits |
| 313 | `fcbe1510` | Reuse grouped tabs when measuring the sidebar (#2595) | 适配 | Side.swift、Spaces.swift 等 3 项 (+57/−7) | 上游复用 grouped tabs 以避免侧栏测量重复扫描。开发分支继续复用 Browser.activeRowIndex().groupedTabRow，并在 ColumnPlan 构建时每组只取成员一次、预存 steps。渲染、活动行与拖放共享结果。 testLooseRowsFollowGroupMembershipAndVisibility |
| 314 | `b3cbd2da` | Keep a failed address out of History when the next page loads (#2596) | 移植 | Browser.swift、Tab.swift (+78/−12) | testOnlyTheTypedNavigationCanCreditItsSource |
| 315 | `966dbbca` | Let a page print again after a visit to another origin (#2597) | 移植 | Browser.swift、Tab.swift (+64/−17) | testLeavingTheOriginResetsTheBlockEvenWhenTheNextPageNeverPrints |
| 316 | `f1196195` | Release sidebar row keys when tabs leave a window (#2598) | 移植 | Browser.swift、Tab.swift (+30/−0) | testClosingLooseTabsDropsTheirKeysButKeepsTheOtherRows |
| 317 | `29f8e3c3` | Clean up the extra window created by profile swipe tests (#2599) | 移植 | OneWindowSwipeTests.swift (+8/−6) | OneWindowSwipeTests.swift |
| 318 | `b89d971b` | Start each tab close button layout with an empty test session (#2600) | 移植 | TabBarCrossTests.swift (+10/−5) | TabBarCrossTests.swift |
| 319 | `487a5eb0` | Keep live update announcements out of unit test windows (#2601) | 适配 | TestWorld.swift (+4/−0) | 保留更新提示隔离。测试套件运行时标记前台工作，避免计时器在后台被降频，结束后释放。 TestWorld.swift |
| 320 | `cb294054` | Allow for a cold WebKit start in the extension load race test (#2602) | 移植 | ExtensionLoadRaceTests.swift (+3/−1) | ExtensionLoadRaceTests.swift |
| 321 | `257512c2` | Set up a blank tab and a writable folder for Home tile tests (#2603) | 移植 | HomeTilesTests.swift (+4/−0) | HomeTilesTests.swift |
| 322 | `a98129e1` | Typed address: tie it to the first navigation, not its exact URL (#2596 review) | 移植 | Browser.swift (+18/−4) | TypedAddressHistoryTests.swift |
| 323 | `37e77a4d` | Address field: option to list bookmarks after places from History (#2544) | 移植 | Browser.swift、Prefs.swift 等 4 项 (+77/−4) | testIsOffByDefaultAndFindable |
| 324 | `72bec2cc` | CHANGELOG: credits for #2581 and #2544 | 移植 | CHANGELOG.md (+2/−2) | 核对 CHANGELOG.md 的最终文本。 |
| 325 | `2f0978c4` | Glass: pages on the glass, and Dusk clears white grounds there, off by default (#2542) | 移植 | Glass.swift、DuskColours.swift 等 10 项 (+54/−7) | extension Browser |
| 326 | `6326eda2` | Pages on the glass: off, pages and Dusk's shade under them are left as they were; doc comment back on the grain | 移植 | Glass.swift、Prefs.swift 等 3 项 (+8/−4) | FollowFileTests.swift |
| 327 | `df387c85` | Peek: every peek in the window as a Mission Control, off unless turned on (#2509) | 适配 | PeekMission.swift、Peek.swift 等 8 项 (+1727/−142) | 全窗口 Peek 概览保留默认关闭和现有快捷键设置。 testTheMissionLaysOutEveryStackWithTheFrontOneFirst |
| 328 | `e121180f` | Error page: what happened, where, and a way back (#2567) | 移植 | Trouble.swift、Stage.swift 等 5 项 (+435/−34) | struct Page: View |
| 329 | `65fb0a9e` | Error page: the mark and its arcs stand still, nothing redrawn while a failed page stays up | 移植 | Trouble.swift (+14/−26) | private struct SiteLabel |
| 330 | `f3372743` | Sign-in suggestions follow the window's glass (#2561) | 移植 | Accounts.swift (+55/−10) | testSignInListFollowsWindowGlass |
| 331 | `90964090` | Same tabs in every window: a deleted space's rows and groups go (#2587) | 移植 | Twins.swift、ICloudSync.swift 等 5 项 (+33/−0) | testDeletingASpaceReleasesOnlyItsSharedRowAndGroups |
| 332 | `ff9259bb` | Ask before moving unsaved forms to a window with different sign-ins (#2535) | 适配 | Browser.swift、Twins.swift 等 3 项 (+155/−10) | 跨不同 sign-in 的窗口移动未保存表单前要确认。本次回流沿用 Browser 问询与目标窗口校验，并从 TabBar 菜单和拖出动作进入，不直接从视图层强行 rehost。 testCancelKeepsTheWholeSelectionAndMoveReopensIt |
| 333 | `6d69c806` | Move to Window: a window never moves tabs to itself, as before | 移植 | Browser.swift (+9/−1) | testMovingToItsOwnWindowDoesNothing |
| 334 | `8c6fe1ee` | Keep private Hide Elements picks on the page where they were made (#2593) | 移植 | Browser.swift、Tab.swift (+43/−21) | testPicksEndWithTheirDocument |
| 335 | `5cbba2e1` | Float video when the Search window moves offscreen (#2585) | 移植 | Browser.swift、App.swift (+126/−33) | FloatUnseenTests.swift、NativePiPTests.swift |
| 336 | `aa310962` | A small window's page commands act on its page, not the window behind (#2548) (#2550) | 移植 | Little.swift、Browser.swift 等 3 项 (+305/−13) | testEachPageCommandHasAKeyTheSmallWindowTakes |
| 337 | `28cddf44` | Double click to rename takes a double-click (#2605) | 移植 | Browser.swift、Prefs.swift 等 8 项 (+82/−29) | tab_click_renames.py |
| 338 | `dce27f46` | Group ⌘-clicked links with their page when enabled (#2540) | 移植 | Browser.swift、Tab.swift 等 7 项 (+172/−21) | testSwitchIsFindableAndOffByDefault |
| 339 | `33d347d6` | Offer other installed browsers from link, tab and bookmark menus (#2538) | 适配 | OtherBrowsers.swift、Tab.swift 等 9 项 (+229/−14) | 在三类菜单共享其他浏览器列表和本地化标题。 testOffByDefaultAndFindable |
| 340 | `363240e0` | Folded pin folders: open pins stay listed under the heading, off unless turned on (#2608) | 移植 | Tab.swift、PinFolders.swift 等 8 项 (+328/−14) | testAFoldedFolderKeepsTheOpenPinsInView |
| 341 | `2c2e7bf6` | Float videos playing inside embedded iframes (#851) (#2554) | 适配 | Browser.swift、Float.swift 等 5 项 (+603/−80) | 保留缓存的 Isolate.watch，将脚本注入范围扩展至子框架。 testIframeFloatIsolationScriptAndSubframeWatch |
| 342 | `0d49dd8c` | Landing follow-ups: credits, keys read through the layout in LittleWindowCommandsTests, ⌘-clicked link groups not read again | 移植 | Prefs.swift (+16/−9) | LittleWindowCommandsTests.swift |
| 343 | `7dd943aa` | http:// pages through an extension's HTTP proxy | 移植 | ExtensionProxy.swift (+212/−19) | testAbsoluteForm |
| 344 | `962fea31` | Extension proxy: a plain request sent straight goes alone on its connection | 移植 | ExtensionProxy.swift (+22/−3) | ExtensionProxyTests.swift |
| 345 | `91228135` | Extension proxy: the answer to a plain request tells the client to close | 移植 | ExtensionProxy.swift (+81/−2) | testAnswerToAPlainRequestCloses |
| 346 | `2d46f506` | Hidden extension pages use the clipboard after real user input (#2311) | 移植 | ExtensionShims.swift、Extensions.swift 等 3 项 (+755/−9) | testWriteTextFallsBackWithSingleUseTokenOnlyWhenWebKitDenies |
| 347 | `643b0cf3` | Zotero Connector's translators run again in their sandbox frame (#2541) | 移植 | ExtensionShims.swift、ExtensionSandbox.swift (+136/−24) | testAPagesOwnPolicyNamesTheSchemeBesideSelf |
| 348 | `2c13e35d` | Inspector: pick Web Inspector or Developer Tools in Settings and View (#2579) | 适配 | Inspector.swift、DevToolsPackages.swift 等 5 项 (+251/−46) | 检查器选择接入设置和显示菜单，保留开发工具包选择逻辑。 test2cInspectorChoiceSwitchesWithoutRestart |
| 349 | `89d7bfff` | View › Inspect with: swap only an inspector already open on the page | 移植 | App.swift、DevToolsPackages.swift 等 3 项 (+16/−2) | struct SearchApp: App |
| 350 | `e109ba1a` | Spotify: show the desktop app's song in the sidebar, off unless turned on (#2551) | 适配 | Spotify.swift、Prefs.swift 等 6 项 (+1372/−2) | 侧栏歌曲显示沿用偏好入口，初始关闭。 testPlayingSongShowsTheRowOnlyWithRoom |
| 351 | `67569a47` | Spotify: say the Album art row loads its cover from Spotify; settings read again | 移植 | Spotify.swift、SettingsIndex.swift 等 3 项 (+7/−6) | FollowFileTests.swift |
| 352 | `da84edbb` | Spotify: Apple events entitlement (Drice's go), artwork over https only, settings as lines in The column (#2551 review) | 移植 | SettingsIndex.swift、Search.entitlements 等 3 项 (+16/−10) | SpotifyTests.swift |
| 353 | `58593379` | Spotify: the Apple events entitlement in the files release builds sign with too | 移植 | Search.passkeys.entitlements、Search.icloud.entitlements (+3/−0) | 核对 Search.passkeys.entitlements 的最终补丁。 |
| 354 | `a48a660f` | Column: an Arc-style look, off unless turned on (#2578) | 移植 | Side.swift、PinFolderViews.swift 等 6 项 (+264/−63) | testArcSidebarDefaultsOffAndPersistsToggle |
| 355 | `28173577` | Floating new tab field: no extra tile after the last page closes (#2642, closes #2625) | 适配 | Browser.swift、Tab.swift 等 4 项 (+94/−8) | 最后一页关闭后清除浮动地址栏多余条目。 testFloatingFieldAfterLastCloseHasNoTileAndGoesAwayOnPickingAPin |
| 356 | `3ffe69c9` | Small window: ⇧⌘O opens the other spaces list (#2641, closes #2624) | 适配 | Little.swift (+56/−2) | 小窗口接入其他空间列表并保留快捷键。 testOpenInAnotherSpaceShortcutUsesTheChevronsMenu |
| 357 | `96d11ecc` | Column: space-map preview rows skip menus, clicks and hover handlers (#2633) | 移植 | Side.swift (+42/−18) | private struct SideRow: View, Equatable |
| 358 | `09779d46` | Own pages: view zoom works on Settings and Search's other pages (#2626) | 移植 | InternalPages.swift、Browser.swift 等 4 项 (+156/−3) | testSpreadSettingsZoom |
| 359 | `9402a224` | History: select several pages and remove them together (#2628) | 移植 | Recall.swift、HistoryPick.swift 等 3 项 (+264/−14) | testForgetKeysRemovesOnlyThosePages |
| 360 | `60ddc641` | Own pages' Actual Size is 100%, not the sites' Page zoom; History's click flags a let | 移植 | Browser.swift、Recall.swift 等 3 项 (+5/−5) | OwnPageZoomTests.swift |
| 361 | `df366145` | Swipe: vertical scrolling in a grid no longer goes back a page (#2636) | 移植 | Tab.swift、Swipe.swift 等 3 项 (+525/−77) | testSidewaysWobbleThenVerticalScrollCancelsSwipe |
| 362 | `7f48ae39` | Spaces: the icon and name follow the slide (#2640) | 移植 | Spaces.swift、SpaceSwipe.swift (+216/−54) | struct SpaceDot: View |
| 363 | `a013405a` | Full screen in this window, off by default (#2632, from #2431; closes #2424) | 适配 | InWindowFullScreen.swift、Tab.swift 等 9 项 (+364/−24) | 窗口内全屏接入 Tab，保留默认关闭的设置。 testAvailableOnCurrentMac |
| 364 | `c0b2a063` | Windows without pins: tabs dragged out open a clean window, as in Arc (#2629, closes #2627) | 适配 | Pinless.swift、Browser.swift 等 15 项 (+248/−46) | 按固定标签显示方式过滤快捷键目标，保留缓存。 |
| 365 | `9105ac99` | Windows without pins: Show/Hide Pins offered only with the switch on (or in a window already without them), PinlessWindowTests, reread key in FollowFileTests; own-page wheel monitor on the main actor | 移植 | App.swift、Pinless.swift 等 4 项 (+102/−5) | testOffAsItComesAndNoMenuItemUntilTurnedOn |
| 366 | `e84cfddd` | ⇧⌘D again lets go of a site dark by itself (#2617) | 移植 | Browser.swift、Dusk.swift (+43/−1) | testTakenBackOnADarkSiteLetsGo |
| 367 | `181bbd3f` | Floating video: resize pointer without the keys (#2573) | 移植 | Float.swift (+50/−1) | testCursorFollowsThePointerWithoutTheKeys |
| 368 | `05b362a6` | ⌘1–⌘9 and ⌘0 go to the page first, as in Safari and Chrome | 移植 | App.swift (+114/−2) | page_number_keys.py |
| 369 | `380c39d2` | page_number_keys: the row's own first tab | 移植 | page_number_keys.py (+5/−1) | page_number_keys.py |
| 370 | `66db803d` | Window zoom and resize: no root view rebuild on every frame (#2577) | 移植 | App.swift、SpaceGradient.swift 等 7 项 (+231/−49) | testWindowRoomCoalescesSubHalfPointUpdates |
| 371 | `238992cc` | Start YouTube Shorts again when Shield strips a prefetched player response (#2630) | 移植 | YouTubeAds.swift (+86/−19) | testShortsOpenedInsideThePageIsStartedAgainOnce |
| 372 | `3e435393` | Shorts kick shares the watch page's playback checks; Shorts test checks its own loads; changelog credit (#2630) | 移植 | YouTubeAds.swift (+29/−36) | YouTubeAdsTests.swift |
| 373 | `cb76c748` | Generate strong passwords and offer to update existing Apple Passwords accounts (#2634) | 适配 | Browser.swift、Forms.swift 等 11 项 (+834/−85) | 生成密码和更新现有账户的提示走账户面板资源。 testChangesRecheckTheExactAccountAndRequireAnAcknowledgement |
| 374 | `a659c75c` | One changelog line with test command and credit; ROADMAP.md is generated, left alone (#2634) | 移植 | ROADMAP.md (+2/−2) | 核对 ROADMAP.md 的最终文本。 |
| 375 | `43869b32` | Search's own passwords keep the step before's name on a new-password form; only Apple Passwords asks for it (#2634) | 移植 | Tab.swift、Browser.swift (+19/−10) | ApplePasswordsTests.swift |
| 376 | `9e441d03` | PAC scripts from extensions run in a sandboxed page (#2623) | 移植 | ExtensionPAC.swift、ExtensionProxy.swift (+712/−42) | testTailchromesPACScript |
| 377 | `1036f579` | PAC page: WebRTC and DNS prefetching off, which its CSP doesn't hold; test; changelog credit (#2623) | 移植 | ExtensionPAC.swift (+26/−1) | testThePACScriptHasNoPeerConnection |
| 378 | `1810e58f` | PAC page: the script isn't run where WebRTC is still there, and only a web content process is ever killed (#2623) | 移植 | ExtensionPAC.swift (+32/−2) | ExtensionPACTests.swift |
| 379 | `97486075` | A site typed without https:// falls back to http:// when https can't connect (#2618) | 移植 | Privacy.swift、Browser.swift 等 3 项 (+72/−0) | testABrokenHandshakeOrARefusalFallsBackToHTTP |
| 380 | `5bfd4263` | HTTPS guess: a link, a form or another site started meanwhile clears the pending http:// retry (#2618) | 移植 | Browser.swift (+9/−0) | extension Browser: WKNavigationDelegate, WKUIDelegate |
| 381 | `b4888429` | Tabs use only system and web fonts, as Safari does: fixes missing kana in canvas labels (#2497) | 移植 | Tab.swift (+36/−0) | testNewPagesUseOnlySystemAndWebFonts |
| 382 | `75657618` | Developer Mode's bar shows on the Split View stage, where every page is drawn by default (#2653) | 移植 | SplitView.swift (+6/−0) | private struct PaneLayers: View |
| 383 | `ce92dcc7` | Swiping back before a link's page commits stops the load and keeps the page on screen (#2649) | 移植 | Tab.swift、Browser.swift 等 3 项 (+104/−8) | testSwipeBackWhileWaitingForTheNextPage |
| 384 | `3519c87f` | Own pages in a tab: a wider centred column on a large window (#2655) | 适配 | Plate.swift、Settings.swift 等 4 项 (+83/−28) | 大窗口内置页面沿用统一列宽与边距。 testListWidthStaysCenteredComfortableColumn |
| 385 | `35c9fe1f` | A closed window's tabs stay in History › Recently Closed past a quit | 适配 | ClosedWindows.swift、Browser.swift 等 5 项 (+249/−2) | 关闭窗口的标签写入持久记录，保留历史菜单恢复命令。 testRememberingSkipsAnEmptyWindow |
| 386 | `b9fe478c` | Pages at 120 Hz reaches websites in the side panel | 移植 | FrameRate.swift、SidePanel.swift (+60/−5) | testWebsitePanelFollowsFrameRateAtCreationAndWhileOpen |
| 387 | `b0fa77ca` | A page cut short after it arrived keeps showing instead of No connection. (YouTube in new tabs) | 移植 | CutShort.swift、Browser.swift (+133/−0) | testAnswers |
| 388 | `f6bc2c06` | Side Panel: a toolbar for the page beside it, and the panel's own, off unless turned on (#2658) | 移植 | SidePanel.swift、App.swift 等 5 项 (+211/−9) | FollowFileTests.swift |
| 389 | `8c84e11a` | Side Panel's toolbar: a long site cut at its start at rest, the field to websites only, tested (#2658) | 适配 | SidePanel.swift (+89/−17) | 侧面板地址在空间不足时保留末尾，输入仍限网站。 testBothSwitchesOffByDefault |
| 390 | `faa7ba7d` | Column: Show only the site as Arc's pill with the Arc look on (#2647) | 适配 | AddressLine.swift、Bench.swift (+174/−11) | 按 Arc 外观开关显示窄栏站点按钮。 testThePillNeedsShowOnlyTheSiteTheArcLookAndTheColumn |
| 391 | `ea92cefc` | Show only the site: a long site loses its start, never its end (#2647) | 移植 | AddressLine.swift (+19/−2) | testTheSiteAloneIsCutAtItsStart |
| 392 | `5569b739` | New Tab fades in as you switch spaces and takes the keys straight away | 适配 | SplitView.swift、Bench.swift 等 11 项 (+521/−160) | 切换空间时保留浮动地址栏的输入焦点。 testSettingsWaitsForTheRowsToStopBeforeDrawing |
| 393 | `2f457fdb` | Page scripts run on matching websites in the side panel (#2644) | 移植 | SidePanel.swift (+103/−0) | testPanelMatchesTheFinalPageAndDropsScriptsOnTheNextLoad |
| 394 | `97a2cdaf` | Site styles and live edits reach websites in the side panel (#2645) | 移植 | SidePanel.swift (+130/−2) | testStyleAtDocumentStartAndLiveEditsStayOnTheirSite |
| 395 | `d60e1850` | An https site in Developer Mode can reach servers on this Mac (#2652) | 适配 | LocalServers.swift、DevMode.swift 等 6 项 (+641/−3) | 按开发者模式和站点控制本地服务访问，沿用脚本缓存。 testOnlyThisMac |
| 396 | `da99d9ac` | Local servers: CORS safelist checked by value, more address and frame tests | 移植 | LocalServers.swift (+63/−10) | testSafelistedHeadersByValue |
| 397 | `247f9236` | Developer Mode: refine the bar, its controls and tooltips | 移植 | DevMode.swift (+464/−38) | final class DevMode: ObservableObject |
| 398 | `ece3cc2e` | Developer Mode bar: the host never truncates into another site's name | 移植 | DevMode.swift (+116/−32) | testBarAddressHost |
| 399 | `3f576a24` | Developer Mode bar: leave a user name before an @ out of the address | 移植 | DevMode.swift (+27/−13) | DevModeTests.swift |
| 400 | `0c01a6b3` | Dialogs: a page's alert, confirm or prompt goes with its tab when the tab closes (#2675) | 适配 | Dialogs.swift、Browser.swift (+76/−6) | 保留警告框按标签切换的生命周期，使用本地化回调更新按钮和标题。 testAnAlertUpOverTheWindowGoesWithItsTab |
| 401 | `05f44de8` | Help › Search Website and the site in the About window (idea 2308) | 适配 | Links.swift、About.swift 等 3 项 (+46/−0) | 帮助与关于窗口使用同一网站地址，标题按语言更新。 testWebsiteIsSearchsOwnSiteOverHTTPS |
| 402 | `ac55804a` | Publish one History change when removing selected pages (#2673) | 移植 | History.swift (+68/−7) | testSelectionPublishesOnceAndKeepsOtherPagesOnTheSameHost |
| 403 | `f0f25be8` | Remove the resize observer when a profile window disappears during the hold (#2674) | 移植 | OneWindow.swift (+32/−6) | testHoldExpiresEvenIfTheWindowIsGone |
| 404 | `23570947` | Keep in-tab address suggestions working across window lifetimes (#2676) | 移植 | SiteCard.swift、TabOffers.swift 等 3 项 (+50/−8) | testReplacingTheFieldKeepsBothObserversUntilTheBrowserGoesAway |
| 405 | `5c31b53d` | Reuse visible tabs and saved group IDs when building a session (#2678) | 适配 | Browser.swift (+75/−4) | 从标签快照复用基础字段，按当前窗口的活动分屏修正触达时间与未读标记。 testOnlySavedPagesKeepGroupsAndGroupOrderIsPreserved |
| 406 | `a4b0eedd` | Avoid repeated folder and pin scans when preparing the sidebar (#2683) | 移植 | PinFolders.swift (+58/−19) | testRepeatedFolderIDsKeepTheFirstAndRowsStayInOrder |
| 407 | `a9a20c5a` | History: a page with and without its trailing slash is one place (#2699) | 移植 | History.swift (+61/−12) | testTrailingSlashIsOnePage |
| 408 | `f79c4c83` | Glass: unfolding clears the folded hole's blur at once (#2661) | 移植 | Fold.swift (+51/−0) | testUnfoldingClearsTheHoleAtOnce |
| 409 | `defff880` | Icons only: Close button on every tab, off unless turned on (#2695) | 移植 | SideIcons.swift、Prefs.swift 等 4 项 (+63/−6) | testCloseButtonOnEveryTabWhenTurnedOn |
| 410 | `f8be7182` | Follow the page in front when moving it to another space (#2679) | 移植 | Browser.swift、SpacesSpread.swift (+72/−8) | testMovingThePageInFrontFollowsItAndABackgroundTabDoesNot |
| 411 | `e0000c4f` | A group's heading let go on the column moves the group, not a junk tab (#2698) | 移植 | Side.swift、Browser.swift 等 4 项 (+144/−14) | testAHeadingsDragIsReadBack |
| 412 | `3d62bc12` | Picked tabs: deselect after a move, and a new group's name ready to type (#2697) | 适配 | NameFieldKeys.swift、Side.swift 等 9 项 (+223/−20) | 多选 tab 移动后需清除 selection，建组后进入名称编辑。本次回流在批量固定/取消固定动作后清空选择，并保留 GroupHeadingShared 拖放身份和新组命名流程。 move_picked.py、name_group_far_down.py |
| 413 | `7a66bbfd` | Spaces side by side: a tab's right-click menu on the panels (#2670) | 适配 | SpacesSpread.swift、Bench.swift 等 3 项 (+437/−5) | 并排空间的标签菜单接入窗口已有命令。 spread_menu.py |
| 414 | `11651339` | Spaces and Bookmarks folder: convert a folder to a space, and a space to a folder (#2703) | 适配 | SpaceFolders.swift、SpaceSwipe.swift 等 9 项 (+365/−10) | 空间与书签文件夹互转由列菜单和 SpaceHeading 提供入口。本次回流复用 askFolderFromSpace 行为，并以双语格式化文案保留空间名称。 space_folder_convert.py |
| 415 | `8cee4b64` | CHANGELOG: credit #2661 #2679 #2695 #2697 #2698 #2699 #2703 | 移植 | CHANGELOG.md (+7/−6) | 核对 CHANGELOG.md 的最终文本。 |
| 416 | `a92f64d3` | A page's file chooser is answered exactly once, so Search can't quit over an unanswered one | 移植 | Dialogs.swift (+56/−0) | testLetGoUnansweredAnswersCancelled |
| 417 | `c62dc8f2` | Optional: the extensions button in the sidebar's top row (#2694, #2693) | 适配 | Side.swift、Prefs.swift 等 5 项 (+301/−15) | 侧栏扩展按钮接入可搜索设置，保留显示偏好。 testOffByDefault |
| 418 | `2444a485` | Your own sites in View › Side Panel (#2691, #2681) | 适配 | SidePanel.swift、Bench.swift 等 5 项 (+276/−2) | 侧面板菜单保留用户站点名称并本地化固定命令。 testKeepingAddsOncePerSiteAndOnlyTheWeb |
| 419 | `d0219c3e` | Extensions: execCommand('copy') from an offscreen document reaches the clipboard (idea 1130) | 移植 | ExtensionShims.swift (+138/−1) | testOffscreenExecCommandCopyFallsBackForClipboardWrite |
| 420 | `cbaa20a6` | The side panel's website is under the blocker, as a tab is (#2660) | 移植 | SidePanel.swift、Shield.swift (+153/−1) | testTheSidePanelsPageIsTunedForItsSite |
| 421 | `eeaad7c7` | Global Privacy Control follows settings in website side panels (#2666) | 移植 | Privacy.swift、SidePanel.swift (+134/−14) | testOpenPanelFollowsGlobalPrivacyControlOnItsNextLoad |
| 422 | `5c8829b3` | Proxy sign-ins are answered by onAuthRequired, and HTTPS proxies followed | 移植 | ExtensionProxy.swift、ExtensionProxyAuth.swift 等 6 项 (+691/−67) | testOneInstalledLaterMayTakeTheProxyOver |
| 423 | `fe06f336` | Proxy sign-ins: ask for webRequest as well, as Chrome does; credit #2696 | 移植 | ExtensionProxyAuth.swift (+20/−4) | testOnlyAnExtensionWithChromesPermissionsMayAnswerASignIn |
| 424 | `f6137e9b` | Proxy sign-ins: the extension in control is asked only when its site access reaches the page, as Chrome asks a blocking listener | 移植 | ExtensionProxyAuth.swift (+23/−7) | testOnlyAnExtensionThatReachesTheAddressHearsOfASignIn |
| 425 | `eb64fab0` | ExtensionProxyTests: availability guard for the hears test | 移植 | ExtensionProxyTests.swift (+1/−0) | ExtensionProxyTests.swift |
| 426 | `6756fe84` | Address bar in the page's colour, with the whole address shown (#2686, #2685) | 移植 | Toolbar.swift、Prefs.swift 等 6 项 (+45/−11) | testPageColourWithTheWholeAddress |
| 427 | `a6818474` | Page-coloured address bar: ink by contrast ratio, alpha over the ground, a line between row and page (#2686) | 移植 | Toolbar.swift (+50/−5) | testPageTintInkOnMidGreys |
| 428 | `25355f0e` | Permission-gated Web MIDI input for connected keyboards (#2704) | 适配 | WebMIDI.swift、WebMIDIScript.swift 等 5 项 (+535/−0) | 把 Web MIDI 的桥接和页面脚本纳入已有 WKUserScript 缓存。 WebMIDIInputTests.swift、web-midi.cjs |
| 429 | `603391c4` | Web MIDI: a page told no isn't asked again until it goes; CHANGELOG credit (#2704) | 移植 | WebMIDI.swift (+19/−5) | 核对 WebMIDI.swift 的最终补丁。 |
| 430 | `05ab66a1` | Web MIDI off unless Settings says so, never in private tabs, asked only after a click or key press (#2704) | 适配 | WebMIDI.swift、Prefs.swift 等 5 项 (+104/−12) | Web MIDI 开关进入脚本缓存键，隐私标签不注入。 testOffByDefault |
| 431 | `b46fd4fb` | Pins: a pinned Split View can be kept in every space, whole, with its layout and sizes (#2690) | 适配 | Browser.swift、TabBar.swift 等 4 项 (+775/−18) | 固定分屏要作为整体跨空间保留布局与尺寸。本次回流继续以 split left 作为唯一代表行，由 SplitTabItem 绘制成员，没有把每页铺成独立 pin。 testKeepInEverySpaceOnOnePageSharesTheWholeSplit |
| 432 | `c2fd1873` | WIP: extension worker restarts wait for their turn instead of being dropped (#2592) | 移植 | Extensions.swift、ExtensionWorkerRestarts.swift 等 3 项 (+339/−21) | testFirstRequestStartsAtOnce |
| 433 | `1909b907` | Extensions: a worker that died or won't start gets a fresh start later instead of being dropped (#2592, idea 2295) | 按最终版移植 | CHANGELOG.md (+1/−0) | 该提交仅调整更新说明，采用后续版本的文字。 |
| 434 | `2184cacb` | Extension restarts: giving up holds until a reload, follow-ups don't keep a context alive, a turn is never taken early (#2592 review) | 移植 | Extensions.swift、ExtensionWorkerRestarts.swift (+30/−12) | testGivingUpHoldsUntilALoadEvenAfterALateStart |
| 435 | `c437eacb` | Extension restarts test: a fresh state starts at once (#2592 review) | 移植 | ExtensionWorkerRestartsTests.swift (+2/−1) | ExtensionWorkerRestartsTests.swift |
| 436 | `06540988` | Limit the rows drawn in very tall sidebar tab groups (#2682) | 适配 | Side.swift (+126/−28) | 长分组不能一次绘制全部行。本次回流把每组完整步长传给 GroupWindow，只绘制当前 band 所需范围，同时保留完整行索引供拖动计算。 testSmallerGroupsStayTogetherAsTheWindowGrows |
| 437 | `e1452d18` | Avoid rebuilding the same sidebar rows when scrolling back (#2688) | 适配 | Side.swift、MergeHint.swift 等 5 项 (+312/−59) | 滚动回到曾显示的侧栏区域时复用 row unit。本次回流保留 ColumnRows/ColumnPlan 缓存边界，组内 steps 不在每个行视图中重算。 testReversingWithinOneRoomReusesTheSameRows |
| 438 | `5290c5ae` | Sidebar: a tall group's drawn rows follow the band when a kept unit is reused (#2688 with #2682) | 适配 | Side.swift (+4/−1) | 复用组行时 band 区间要跟随当前窗口。本次回流在 ColumnRows 绘制单元时保留 ColumnPlan.Unit.bands，并交给 GroupWindow 计算窗口，避免复用旧屏幕区间。 |
| 439 | `fe2e4471` | Spend less time checking Unicode typos in address suggestions (#2669) | 适配 | Fuzzy.swift、History.swift (+36/−6) | 按允许距离限制候选范围，保留 fork 的索引入口。 testTypoAcrossTitleAndAddressKeepsWordBoundaries |
| 440 | `5875603a` | Fuzzy tests: decomposed and precomposed accents both ways, Japanese and Chinese words (#2669 review) | 移植 | AddressCommandTests.swift (+18/−0) | testTypoMatchingIgnoresHowAccentsAreSpelled |
| 441 | `4fc83349` | Remove the home page suggestion when its last history entry is deleted (#2687) | 移植 | History.swift (+120/−1) | testRemovingLastPageAlsoRemovesTheHiddenHomeFromTheFieldAndDisk |
| 442 | `0f64cb52` | History: the hidden home taken along with a site's last page keeps the site's icon (#2687 review) | 移植 | History.swift (+33/−5) | testTheHiddenHomeGoesButTheSitesIconStays |
| 443 | `074926f9` | Tests: the Lights pass that AppKit moves a button inside moves something itself (#2577 calls moved only then) | 移植 | LightsTests.swift (+6/−0) | LightsTests.swift |
| 444 | `a5c720dd` | Tests: moving a tab out uses a window still open (a retired window moves nothing since #2535) | 移植 | TabCloseTests.swift (+3/−0) | TabCloseTests.swift |
| 445 | `38f8fbb7` | Search 1.0.30 | 移植 | WhatsNew.swift、package.json 等 3 项 (+58/−10) | enum WhatsNew |
| 446 | `90a4c0fd` | Updates: new ML-DSA feed keys, a backup key the app also accepts, and a switch for the one unsigned feed of a key change | 移植 | Updater.swift、publish.sh 等 3 项 (+87/−10) | testASignatureFromTheBackupKeyPasses |
| 447 | `da77e742` | Updates: publish.sh takes the signature file only as the app does, and refuses an unreadable key; build.sh refuses unsigned plus a key (secrev) | 移植 | publish.sh、build.sh (+10/−1) | 核对 publish.sh 的最终补丁。 |
| 448 | `27c05c17` | Respect the selected inspector in the Developer Mode bar (#2754) | 移植 | DevMode.swift (+4/−1) | struct DevBar: View |
| 449 | `833bbe29` | Settings › Browsing › Pages: choose the languages translated as pages open, on this Mac (#2709) | 适配 | Translate.swift、Prefs.swift 等 4 项 (+179/−26) | 将自动翻译语言选择接入 fork 的双引擎翻译设置及沉浸式翻译。 testExistingRulesSurviveAnExplicitPause |
| 450 | `05f8b432` | Translation: an element marked hidden that the site shows anyway is translated; changelog (#2709) | 适配 | Translate.swift (+2/−1) | 脚本位于 TranslateScript.swift，保留拆分后的页面脚本和界面。 |
| 451 | `8c5a191c` | Translation: changelog and a test for a shown element marked hidden (#2709) | 移植 | TranslateTests.swift (+5/−0) | TranslateTests.swift |
| 452 | `8e809f6c` | Split View: Remove from Split View on a middle page keeps the rest one split after a relaunch (#2724) | 适配 | Browser.swift、Bench.swift 等 4 项 (+494/−6) | 从分屏移除中间页后其余页面仍保持一个 split。本次回流保留 inRow 参数路径和 TabBar/SplitControls 两个入口，避免菜单动作拆分剩余页面。 testTheMiddlePageOfThreeGoesAfterTheOthersWhichStayOneSplitAfterARelaunch |
| 453 | `eac98b65` | Fit four compact favourites across the Arc-style sidebar (#2739) | 移植 | Side.swift、Extensions.swift 等 3 项 (+260/−34) | testArcFavouritesKeepTheirColumnsOnAShortLastRow |
| 454 | `93092d75` | Sidebar: resize the page with the column (#2662) | 移植 | App.swift、SplitView.swift 等 6 项 (+102/−11) | testLiveReflowIsOffByDefaultFindableAndTurnsOn |
| 455 | `b200a628` | Fix sidebar to enable scrolling of bookmarks with tabs (#2762) | 适配 | Side.swift (+101/−28) | 书签和标签共用侧栏滚动范围，保留分组布局。 sidebar_bookmarks_scroll.py |
| 456 | `a7275e15` | Split View: opening and closing is one smooth move (#2707) | 移植 | PaneStage.swift、SplitView.swift 等 3 项 (+198/−57) | final class PaneStage: NSView |
| 457 | `4102aceb` | Split View: a page's own toolbar at the window's top hears a press on its buttons' upper part (from #2723) | 移植 | SplitControls.swift、SplitView.swift (+10/−2) | struct PaneToolbar: View |
| 458 | `807372ae` | Find: a word in the page and in a sealed frame is found in both | 适配 | PageFind.swift (+262/−37) | 保留查找缓存，按目标 frame 执行脚本并传递定位参数。 PageFindHarness.swift |
| 459 | `69b9aab5` | Folded pin folders: open pins of the folders inside stay in view too | 移植 | PinFolders.swift、Prefs.swift 等 3 项 (+19/−17) | testAFoldedFolderKeepsTheOpenPinsOfTheFoldersInside |
| 460 | `f3a5336f` | Site styles: the installed fonts a style names are handed to its page | 移植 | SiteFonts.swift、Browser.swift 等 4 项 (+230/−1) | testTheNamesAStyleGives |
| 461 | `1de19fd1` | Changelog: find in artifacts, open pins in subfolders, fonts in site styles | 移植 | CHANGELOG.md (+3/−0) | 核对 CHANGELOG.md 的最终文本。 |
| 462 | `10eee5b1` | Settings: three lines get their switch back, drawn by their own page (#2736, closes #2727) | 移植 | Settings.swift (+80/−3) | testEveryRowsControlIsInItsPagesFunction |
| 463 | `eff59a1d` | Peek into folded folders: from one folder to the next, the next one's list comes (#2748, closes #2747) | 移植 | FolderPeek.swift (+172/−11) | testFromAnOpenListToTheNextFolder |
| 464 | `4be3f9b9` | Liquid Glass tabs: the glass stays inside the row when a tab closes (#2743, closes #2742) | 移植 | LiquidTab.swift、TabBar.swift (+66/−3) | testGlassTargetsTheNewEndOfTheRunOnlyWhenItFits |
| 465 | `20dfbb9f` | Glass: Dark layer, a slider for black over the glass, 0% by default (#2721, closes #2720) | 移植 | Settings.swift、Prefs.swift 等 4 项 (+54/−3) | testDarkLayerSitsInTheGlassRow |
| 466 | `5e2de394` | Welcome: more finish, the same four pages and words (#2712, closes #2692) | 适配 | Welcome.swift、Bench.swift (+523/−106) | 保留引导页结构，使用可切换的提示文本。 testStepsBehindAreDoneTheOneHereIsABarTheRestAhead |
| 467 | `5f3bf15e` | Full screen: the tabs hidden with ⌘S come back at the top of the screen, under the menu bar (#2728, #2763, closes #2718) | 移植 | Fold.swift、Browser.swift (+146/−10) | testFoldedStripFollowsTheFullScreenMenuBar |
| 468 | `f5a67281` | Address bar in the page's colour: no white flash between two pages (closes #2729) | 移植 | Tab.swift (+11/−2) | ArcToolbarTests.swift |
| 469 | `67931350` | View › Toggle Dark Mode, from the menu, the address field or a key of your own (closes #2758) | 适配 | Design.swift、Prefs.swift 等 5 项 (+48/−1) | 外观切换共用菜单命令、地址命令和快捷键。 testGoesToTheOther |
| 470 | `5b9c0522` | WebRTC kept to an extension's proxy is refused when set (#2715) | 移植 | ExtensionShims.swift (+36/−1) | testWebRTCKeptToTheProxyIsRefusedWhenSet |
| 471 | `e701aeeb` | CHANGELOG: #2715 | 移植 | CHANGELOG.md (+1/−0) | 核对 CHANGELOG.md 的最终文本。 |
| 472 | `c34700d0` | chrome://extensions opens Settings › Extensions (#2710) | 移植 | InternalPages.swift (+26/−0) | testChromesExtensionsPageIsSettingsExtensions |
| 473 | `90e5ea35` | CHANGELOG: #2710 | 按最终版移植 | CHANGELOG.md (+1/−0) | 汇总重复条目、清理冲突或采用后续修订的更新说明。 |
| 474 | `7fd0131a` | chrome://extensions: a web page, a coding agent and the side panel are kept from it as from search://settings, tested (#2710 review) | 适配 | ChromeExtensionsPageTests.swift (+37/−2) | 用空标签直接加载测试页，避免 about:blank 与测试页竞争导航，仍验证网页不能打开内部设置。 testItOpensNoDoorSearchsOwnAddressDoesnt |
| 475 | `cf666339` | Coding agents: name Hermes beside Claude Code and Codex (#2751) | 移植 | SettingsIndex.swift、search-mcp 等 3 项 (+5/−4) | enum SettingsIndex |
| 476 | `36865d2f` | CHANGELOG: #2751 | 移植 | CHANGELOG.md (+1/−0) | 核对 CHANGELOG.md 的最终文本。 |
| 477 | `cb63d937` | The accounts under a sign-in's name box match anywhere in the name (#2761) | 移植 | Accounts.swift、Browser.swift 等 3 项 (+91/−32) | testANameIsFoundByAnyPartOfIt |
| 478 | `be8ca497` | CHANGELOG: #2761 | 移植 | CHANGELOG.md (+1/−0) | 核对 CHANGELOG.md 的最终文本。 |
| 479 | `1810c40a` | Restore more layout choices from Search settings files and make import easier to find (#2725) | 适配 | SettingsTransfer.swift、ImportPanel.swift 等 4 项 (+272/−11) | 对照设置值生成导入预览，协议与 UI 语言分离。 testLayoutSurvivesExportImportAndRelaunch |
| 480 | `5549d688` | CHANGELOG: #2725 | 移植 | CHANGELOG.md (+1/−0) | 核对 CHANGELOG.md 的最终文本。 |
| 481 | `18d788b5` | Settings files: a file naming anything but looks turns nothing on, tested (#2725 review) | 移植 | SettingsTransferTests.swift (+19/−0) | testAFileCanTurnOnNothingSensitive |
| 482 | `56cc054b` | AppleScript can set a tab's URL, off unless turned on, http and https only (#2668) (#2717) | 移植 | Scripting.swift、Bench.swift 等 6 项 (+323/−8) | testTheDictionaryLetsAScriptSetATabsURL |
| 483 | `1acd1d65` | CHANGELOG: #2717 | 移植 | CHANGELOG.md (+1/−0) | 核对 CHANGELOG.md 的最终文本。 |
| 484 | `2c0b460a` | Side panel: keep its website when it closes, off unless turned on (#2713) | 移植 | SidePanel.swift、Prefs.swift 等 9 项 (+356/−15) | testClosedAndOpenedAgainIsTheSamePage |
| 485 | `643b241e` | Side panel: keep no website of the private window, and none of a deleted profile (#2713 review) | 移植 | SidePanel.swift、Profiles.swift (+14/−2) | testNothingIsKeptOfThePrivateWindow |
| 486 | `e9819cb4` | CHANGELOG: #2713 | 移植 | CHANGELOG.md (+1/−0) | 核对 CHANGELOG.md 的最终文本。 |
| 487 | `bf98aac0` | Side panel: the kept website goes with any space's sign-ins erased, by sync or an extension's clear too, and the private window isn't told where it was (#2713 review) | 移植 | SidePanel.swift、Spaces.swift 等 3 项 (+31/−2) | testThePrivateWindowIsNotToldWhereAnotherWasLeft |
| 488 | `8339b879` | Extensions: a request naming ftp:, ws: or wss: is asked for without them (Proton VPN's Next) | 移植 | ExtensionShims.swift (+81/−1) | testProtonVPNsFirstStepIsAskedWithoutThem |
| 489 | `717e7294` | Extension popups: an empty page as tall as its view is no longer shown, or kept, as a thin white strip | 移植 | ExtensionPopup.swift (+40/−8) | testAnEmptyPageAsTallAsItsViewCountsAsEmpty |
| 490 | `ca92c224` | Extension popups: nor as a line across, and the live test covers both | 移植 | ExtensionPopup.swift (+15/−9) | ExtensionPopupSizingTests.swift、extension_popup_slow.py |
| 491 | `724737d9` | Site styles: fonts go only to the site the style is for, even with another page on its way (f3a5336f review) | 移植 | SiteFonts.swift、SidePanel.swift 等 4 项 (+24/−10) | SiteFontsTests.swift |
| 492 | `a4e61557` | Preserve Mac bookmarks when an iPhone syncs a stale list (#2756) | 适配 | ICloudSync.swift、BookmarkSync.swift 等 5 项 (+481/−46) | 使用新版 BookmarkSync 批次接收和恢复备份，更新本地同步测试替身。 testLatestWinsConflictingEditsOfTheSameBookmark |
| 493 | `7cbcee61` | iCloud bookmarks: a list missing half is a wiped one, a folder counts for what it holds, a missing or unreadable part never stops them for good, copies kept sparingly (#2756 review) | 移植 | BookmarkSync.swift、SYNC.md 等 4 项 (+269/−74) | testAStaleListDoesntTakeAFolderAway |
| 494 | `1db4d28b` | iCloud bookmarks: an only bookmark deleted goes, two under one id both stay, an unreadable or broken copy never holds sync, nothing lost between two parts, stamps and fetches never go backwards; several devices tested in random orders (#2756 review) | 移植 | BookmarkSync.swift、ICloudSync.swift 等 3 项 (+611/−26) | testMacsAddingAndDeletingLoseNothingAndSettle |
| 495 | `2a11c69b` | Let pinned folders sit between rows or below the last pin (#2740) | 移植 | PinFolders.swift、BrowserPinFolders.swift 等 5 项 (+236/−56) | testDragFoldedFolderBelowLastPinAndOpenItThere |
| 496 | `f5796e7e` | Sync keeps a pinned folder's place among its pins as it is on each Mac (#2740 review) | 移植 | SyncMerge.swift、ICloudSync.swift (+26/−0) | testAFoldersPlaceAmongThePinsStaysThroughASync |
| 497 | `de630f04` | Pins are kept and synced in one order wherever a folder stands on this Mac, so two Macs never rewrite each other's list (#2740 review) | 移植 | PinFolders.swift、Browser.swift (+38/−2) | testWhereAFolderStandsNeverChangesTheListKept |
| 498 | `f90c2d9d` | Settings: Suggest strong passwords says which setting it is missing (#2746, closes #2745) | 移植 | SettingsIndex.swift (+45/−5) | testStrongPasswordHintNamesTheMissingSettingInEitherTabLayout |
| 499 | `80b26a82` | Spaces of every profile in the row of space buttons, off unless turned on (#2737) | 移植 | Spaces.swift、Side.swift 等 6 项 (+98/−10) | enum Spaces |
| 500 | `48aa4898` | Spaces of every profile: the key in a button's tip is its own, and a set room beside the top tabs and in the icon column | 适配 | Spaces.swift (+47/−6) | 空间按钮的提示使用各自快捷键，延续本地化显示。 testTheRowShowsThoseAroundTheOneOnScreen |
| 501 | `c35f0e04` | Spaces of every profile: the row's list follows a profile's change of home too, and two profiles, the private window and the sign-ins are tested (#2737 review) | 移植 | Spaces.swift、Profiles.swift (+49/−0) | testEveryProfilesSpacesAsTheMenuHasThem |
| 502 | `d551c7f7` | User agent: the Safari this Mac's WebKit belongs to, not a newer one installed (#2366) | 移植 | Tab.swift (+78/−17) | testSafariOnTheMacsOwnWebKitIsBelieved |
| 503 | `015dd647` | Downloads: asked again when the server hung up during the save panel, and a file on exFAT keeps its identity (#2767) | 适配 | Browser.swift、Fetching.swift (+120/−6) | 保留 lstat 时间戳，增加 exFAT 对同一文件的判断。测试服务器每 32 毫秒发送 64 KiB，降低计时器延迟的累积影响。 testAServerThatHungUpDuringTheSavePanelIsAskedAgain |
| 504 | `1736aac8` | Darken pages: an edit no longer writes Search's light colour into the text (#2769) | 移植 | DuskColours.swift (+188/−11) | testJoiningLinesLeavesNoColourOfOurs |
| 505 | `0315a4b5` | Sleep: a page stays awake while its pop-up window is open (#2749) | 移植 | Sleep.swift (+204/−0) | testAPageStaysAwakeUntilItsPopupWindowCloses |
| 506 | `35c2b019` | End a closed tab's page process that ran out of threads (animated images) (#2757) | 移植 | Stuck.swift (+71/−6) | stuck_process.py |
| 507 | `34d1ba86` | Keep Play/Pause on the paused tab during brief app switches (#2732) | 移植 | MediaKeys.swift (+103/−13) | testBriefSwitchBetweenWindowsKeepsAnOlderPause |
| 508 | `6960d1ac` | Sleep: Limit memory of open pages, off unless chosen (#998) (#2750) | 适配 | PageLimit.swift、Settings.swift 等 5 项 (+815/−5) | 保留按进程统计和最近使用保护。测试自建的 WebKit 配置也允许后台脚本运行，按整套隔离运行。 testTheOneUsedLongestAgoGoesFirst |
| 509 | `b18db9d1` | Memory limit test: a page beside another shares its pool, as macOS 26 insists (#2750 review) | 移植 | PageLimitTests.swift (+6/−1) | PageLimitTests.swift |
| 510 | `2c0ceb06` | Close the leftover tab when a link opens an app (#2714) | 移植 | LeftoverTabs.swift、Browser.swift 等 6 项 (+318/−6) | testAppLinksLeaveTheirPageOverButEmailAndPhoneLinksDont |
| 511 | `7a97688b` | Leftover tab: a line of its row, a page with something typed stays, and one behind brings nothing forward (#2714 review) | 适配 | LeftoverTabs.swift、SettingsIndex.swift (+29/−16) | 保留有输入的标签，后台标签关闭不抢焦点。 SettingsIndexTests.swift、settings_layout.py |
| 512 | `e4a4a8a2` | Leftover tab test: the page itself goes, one behind moves nobody (#2714 review) | 移植 | LeftoverTabsTests.swift (+48/−0) | testThePageThatHandedItsLinkOnGoesAndNothingElse |
| 513 | `5f676e7b` | Downloads: one that failed before its first measurement still owns the file it began (#2767) | 移植 | Fetching.swift (+16/−1) | final class FetchEntry: ObservableObject, Identifiable |
| 514 | `05c77aef` | ⌘T's floating field: words typed over a private page don't come back over a regular one (#2771) | 移植 | Browser.swift (+85/−1) | testWordsFromAPrivatePageDoNotReachARegularOne |
| 515 | `cee8dbc1` | Private words leave the field whichever way a regular tab comes in front, and the field from any app keeps none for a regular page (#2771 review) | 移植 | Browser.swift、Launcher.swift (+125/−2) | testTheOnlyPrivateTabMovedAwayTakesItsWordsWithIt |
| 516 | `c6e8a269` | Apple Passwords keeper: a session of its own, and how it ended said in the log | 移植 | AppleKeeper.swift、Bench.swift 等 3 项 (+280/−9) | testTheKeeperHasASessionOfItsOwn |
| 517 | `ba0ebdfa` | Apple Passwords keeper: its end is always collected, and a logout still reaches it, tested (review) | 移植 | AppleKeeper.swift (+40/−8) | testTheKeeperIgnoresNoSignalAndStaysInTheLoginSession |
| 518 | `062c9b08` | ⌘W closes the new tab left beside pins, a sleeping feed wakes where it was, and a small window over a full-screen app is a panel | 移植 | StayBehind.swift、Little.swift 等 4 项 (+204/−18) | testTheNewTabLeftBesidePinsClosesTheWindowWithTheLastPageSetting |
| 519 | `b3f2469f` | Sync with iCloud: what iCloud refused or a quit lost is offered again, and Settings says so until it is in | 移植 | ICloudSync.swift (+175/−13) | testSpacesICloudRefusedGoUpLaterAndReachTheOtherMac |
| 520 | `b5fac9d5` | Sync with iCloud: a refused record is offered less and less often, bookmarks too, never over a version this Search can't read (review) | 移植 | ICloudSync.swift (+155/−11) | testAnOlderLedgerFindsBookmarksThatNeverWentUp |
| 521 | `2038201e` | Extensions: a content script's connect(null, {name}) keeps the port's name in its place, so Keeper runs on pages again | 移植 | ExtensionShims.swift (+90/−4) | testAKeyedConnectKeepsEveryShapeChromeTakes |
| 522 | `f26a5cd9` | Extensions: sendMessage(null, message) hands the extension's other pages the message, not null | 移植 | ExtensionShims.swift (+37/−2) | testAMessageSentWithANullIdIsTheOneOtherPagesAreGiven |
| 523 | `f5acc2e0` | Extensions: a copy with text/html from an offscreen document reaches the clipboard, as written (idea 1130) | 移植 | ExtensionShims.swift (+290/−23) | testExecCommandCopyCarriesTheListenersHTMLAsWritten |
| 524 | `c7e7265f` | Extensions: HTML an extension page copies is written as the extension wrote it, also where WebKit takes the copy itself | 移植 | ExtensionShims.swift (+118/−53) | testHTMLWebKitCopiedIsWrittenAgainAsWritten |
| 525 | `cddd1701` | Extensions: HTML put in a copy through its items is noted like setData's, and what is taken out again isn't written | 移植 | ExtensionShims.swift (+40/−3) | ExtensionClipboardTests.swift、extension_offscreen_html.py |
| 526 | `8ccd9a11` | Bounce at the top and bottom of pages is a switch again, off unless turned on | 移植 | Prefs.swift、SettingsIndex.swift 等 3 项 (+43/−16) | testBounceIsASwitchAgain |
| 527 | `975cfa33` | A suggestion clicked, ⇧Return and ⌘Return with a site go where Return goes (#2791) | 移植 | Browser.swift (+212/−15) | testARowClickedOverAPeekChangesThePeek |
| 528 | `113840da` | A site picked in the address field is for that field's words alone (#2792) | 移植 | Browser.swift (+167/−7) | testTheAddressFieldSearchesTheSite |
| 529 | `f44ef3f5` | ⌘K finds an open tab by its address whatever the case (#2793) | 移植 | Browser.swift (+65/−1) | testAddressInCapitalsIsFoundWhateverTheCaseTyped |
| 530 | `175e0ff3` | The window-centred address field moves smoothly as the tabs column is resized (#2815) | 移植 | App.swift、Omnibox.swift (+71/−28) | testRecordedThresholdDoesNotJump |
| 531 | `8d505845` | Address field: the row chosen says Switch to Tab, and an open tab and a search with the same words are two rows (#2783) | 适配 | Omnibox.swift、Browser.swift 等 3 项 (+90/−0) | 切换标签与搜索保留为两条候选，选中态翻译单独处理。 testAnOpenTabAndASearchWithTheSameWordsAreDifferentRows |
| 532 | `904e12ab` | Address field: Switch to Tab isn't said in ⌘K, and a page of Search's own clicked in ⌘T isn't kept for the next (#2783, #2791) | 移植 | Omnibox.swift、Browser.swift (+21/−24) | testAnOwnPageClickedInTheFloatingFieldIsNotKeptForTheNext |
| 533 | `039332dd` | Arc-style sidebar: one or two favourites fill the first row (#2818) | 移植 | Side.swift (+72/−6) | testOneOrTwoFavouritesFillOnlyTheirSingleRow |
| 534 | `cf09e9d7` | Bookmarks in the sidebar go to their open tab, off unless turned on (#2784) | 移植 | Browser.swift、Prefs.swift 等 6 项 (+159/−2) | testGoesToTheTabOnTheBookmark |
| 535 | `3fb61bc1` | New tab row on top, wherever new tabs open, off unless turned on (#2788) | 适配 | SettingsIndex.swift、Side.swift 等 5 项 (+103/−17) | 新标签行位置独立于新标签打开位置，沿用默认关闭。 testOffByDefaultAndALineOfNewTabPosition |
| 536 | `8ec297a2` | The playing video goes into picture in picture as you scroll past it, off unless turned on (#2733) | 适配 | ScrolledPast.swift、Browser.swift 等 11 项 (+418/−15) | 把 ScrolledPast 的开关纳入 Tab 脚本缓存，避免偏好变更后复用旧脚本。 testOffUnlessTurnedOnAndApartFromTheOtherChoices |
| 537 | `5bbf2215` | History: checkboxes to select, a click on the row opens the page (#2657) | 移植 | Recall.swift、HistoryPick.swift (+71/−153) | testShiftRangeKeepsSelectionsOutsideTheSpan |
| 538 | `3ce7fd1e` | History: the check in the mark's place, and the list's keys kept | 移植 | HistoryPick.swift、Recall.swift (+128/−10) | testTheCheckPicksARowAndDeleteRemovesIt |
| 539 | `50f05ad1` | Picking a tab tells the window only what changed (#2817) | 移植 | Bench.swift、Browser.swift (+82/−3) | testPickingAnotherTabDoesNotNotifyWhenSummoningAndEditingAreAlreadyOff |
| 540 | `c259f363` | Tabs across the top: a pick makes only the tabs it changes (#2813) | 适配 | TabBar.swift (+271/−29) | 多选动作只修改所选 tab，并在批量动作后清空选择。本次回流保留 pickedTabs 菜单路径，逐项调用 Browser 操作后 clearTabSelection。 testARowThroughEveryChangeLooksAsOneMadeAfresh |
| 541 | `eafc6adb` | A trackpad takes over from the wheel's glide (#2821) | 移植 | Tab.swift、WheelGlide.swift (+8/−2) | final class PageView: WKWebView, NSTextContent |
| 542 | `0edadca5` | Peeks: seen again after Close All Peeks, and ⌘F looks in the peek; Sequoia's window buttons without a grey ring (#2798, #2799, #2800) | 移植 | Browser.swift、Stage.swift 等 7 项 (+222/−20) | testFindLooksInThePeekInFront |
| 543 | `548be7eb` | Tabs across the top: hidden with ⌘S, they come out under an auto-hidden menu bar on the desktop too (#2796) | 移植 | Fold.swift、Browser.swift (+67/−10) | ColumnCoverHoverTests.swift、FoldDwellTests.swift |
| 544 | `b2b7f992` | Darken pages: words copied or cut keep the site's own colours (#2773) | 移植 | DuskColours.swift (+83/−1) | DuskHarness.swift |
| 545 | `598cf45a` | Tabs under the desktop's hidden menu bar: only on a screen that has one (#2796 review), and the changelog | 移植 | Browser.swift (+10/−1) | final class Browser: NSObject, ObservableObject |
| 546 | `dbcbe249` | Keep the site and scheme readable in a narrow address bar (#2801) | 适配 | AddressLine.swift、Address.swift (+86/−4) | 窄地址栏保留协议与站点可读区域。 testAddressPartsKeepTheSchemeAndAuthoritySeparateFromLongPaths |
| 547 | `6452fd6b` | Address bar: no sliver of the path after a cut site, and the port after a right-to-left host (#2801) | 移植 | AddressLine.swift (+37/−12) | testThePortStaysAfterAHostWrittenRightToLeft |
| 548 | `24179990` | Address bar: a backslash ends the site too, and the spoken address carries no direction marks (#2801) | 适配 | AddressLine.swift (+103/−24) | 站点截断包含反斜杠，辅助朗读使用无方向标志的地址。 testTheSiteEndsWhereTheWebSaysItDoes |
| 549 | `01382faf` | An agent or a script that hangs up before its answer no longer ends Search | 移植 | AgentControl.swift、Bench.swift (+118/−2) | testAConnectionAlreadyHungUpIsQuiet |
| 550 | `e5065483` | The keeper's connection is quiet before it is made, and the tests that prove it | 移植 | AppleKeeper.swift (+78/−18) | testAConnectionAlreadyHungUpIsQuiet |
| 551 | `47340414` | The address fades with the page as you switch spaces (#2823) | 移植 | SpaceSwipe.swift、Spaces.swift 等 6 项 (+329/−80) | testAddressFollowsTheWebPreviewAndReturnsOnReversal |
| 552 | `69172c55` | Spaces: back to a pair, its address comes with its pages, and a line fading out edits nothing (#2823) | 移植 | Spaces.swift、AddressLine.swift (+61/−0) | testComingBackToASplitDrawsItsAddressWithItsPages |
| 553 | `38d4b302` | Review the changes before importing a settings file (#2787) | 适配 | SettingsTransfer.swift (+256/−114) | 在导入预览视图翻译差异，保留原始配置值用于比较。 testReviewUsesTheSameValidationAsImportAndWritesNothing |
| 554 | `a0042e3f` | Settings import: rules of yours that go are said above the list | 适配 | SettingsTransfer.swift (+18/−0) | 将移除的用户规则在预览列表前单列。 testOnlyRulesOfYoursThatGoAreWarnedAbout |
| 555 | `42bcbc3c` | Settings import: rules added where there were none say so (#2787) | 移植 | SettingsTransfer.swift (+2/−1) | struct SettingsTransfer: Codable, Equatable |
| 556 | `263ed67f` | Settings import: tests for what a file turns off, unknown keys and bad files (#2787) | 移植 | SettingsTransferTests.swift (+38/−1) | testWhatAFileTurnsOffIsSaidAndItsOwnWordsNeverAre |
| 557 | `78e06831` | Match each agent tab to its Stop control (#2786) | 适配 | AgentBanner.swift、AgentControl.swift 等 6 项 (+82/−6) | agent tab 的 Stop 标记要匹配对应控制。本次回流保留 AgentTabName/AgentMark 的 tab owner 绑定，在侧栏、分屏标题和顶栏分别渲染，并让扬声器角标优先占位。 testSameNameSessionNumbers |
| 558 | `37b0c70e` | Agent names: one written like another's label is numbered too, and can't break a line | 移植 | AgentControl.swift (+22/−3) | testNamesThatReadTheSameShareNumbers |
| 559 | `21b0029b` | Agent names: look-alike letters share numbers too, invisible ones go, and the tooltip says the program (#2786) | 移植 | AgentControl.swift、InternationalDomain.swift 等 3 项 (+55/−9) | AgentCardTests.swift |
| 560 | `de307515` | Reading mode: a reference definition quoted inside a longer fence stays in the example (#2847) | 移植 | Markdown.swift (+25/−9) | testReferenceDefinitionsInsideAnOuterFenceStayInTheExample |
| 561 | `b43f1b6b` | Darken: words typed after a deleted coloured word keep its own colour (#2836) | 移植 | DuskColours.swift (+86/−16) | testWhatIsTypedForADeletedWordHasTheWordsOwnColour |
| 562 | `b06dbb89` | Arc-style sidebar: a quieter stop at four favourites, marked only on the way in (#2814) | 移植 | Side.swift (+101/−29) | testArcWidthPickupAndShouldersStayContinuous |
| 563 | `ce95c38c` | Downloads: Open for a finished file, and a mark on its line (#2830) | 适配 | Browser.swift、App.swift 等 3 项 (+53/−9) | 下载完成后的打开命令接入本地化菜单。 testLineMarksADownloadComingInThenSaved |
| 564 | `baf181d5` | Back to Pinned Page: a command, in the Tabs menu and for a key of your own (#2832) | 适配 | PinIconHome.swift、Shortcuts.swift 等 4 项 (+41/−2) | 标签菜单和快捷键复用返回固定页面的命令。 testBackToPinnedPageTakesAWanderedPinHome |
| 565 | `7b25df97` | Tabs put away with ⌘S: a line says what brings them back, once (#2835) | 适配 | Fold.swift、Settings.swift 等 3 项 (+82/−3) | 一次性折叠提示保留本地化恢复键名称。 testTheFirstFoldSaysWhatBringsTheTabsBackOnce |
| 566 | `74f74ba7` | Sidebar player: expand on hover, with seek, ±10 seconds and volume, off by default (#2726) | 适配 | HoverPlayer.swift、MediaTimeline.swift 等 8 项 (+650/−22) | 侧栏播放器悬停展开含 seek、快进和音量控制。本次回流保留 PlayerRow 的独立交互，并在 ColumnPlan 计入播放器高度，避免滚动范围少算。 testTimeline |
| 567 | `8ab91019` | Test that a script gone before its answer leaves the bench running (#2842) | 移植 | BenchClientGoneTests.swift (+78/−1) | testAScriptGoneBeforeItsAnswerLeavesTheBenchRunning |
| 568 | `090bfc97` | Extensions: a command for the button's list, in the View menu and for a key of your own | 适配 | Extensions.swift、App.swift 等 4 项 (+120/−2) | 扩展列表命令共用菜单标题和快捷键配置。 testOpensAndClosesTheListInEveryLayout |
| 569 | `3aea4703` | Dialogs: a page asking in a loop is answered as dismissed (#2877) | 移植 | Dialogs.swift、Browser.swift (+67/−1) | AlertLoopTests.swift |
| 570 | `28583b68` | Dialogs: stop a page asking in a loop by a box to tick, not on its own (#2877) | 移植 | Dialogs.swift、Browser.swift (+41/−17) | testAPageAskingInALoopCanBeStoppedAfterTheThird |
| 571 | `fc5c6c41` | Downloads: a page's own file survives a folder that refuses WebKit, and a name too long is cut | 移植 | Browser.swift (+229/−3) | testAPagesFileLetGoAtOnceIsSavedAndLeavesNothingBehind |
| 572 | `ace52a70` | History: score each page once when pruning and writing (#2859) | 移植 | History.swift (+7/−4) | final class History: ObservableObject |
| 573 | `8136ce26` | History: search titles in their lowercased copy instead of lowercasing each one (#2860) | 适配 | History.swift (+25/−2) | 标题查询读取已缓存的小写 UTF-8 范围，避免对每条访问记录再次转换。 testEverythingMatchesTitleOrAddress |
| 574 | `2b644749` | Changelog for #2859 and #2860 | 移植 | CHANGELOG.md (+1/−0) | 核对 CHANGELOG.md 的最终文本。 |
| 575 | `958fdd23` | Extensions: Recall's website finds the Recall installed from the Chrome Web Store (idea 1159) | 适配 | ExtensionExternal.swift (+98/−4) | 外部消息脚本只识别已加载的商店扩展，按 profile 缓存并随 contexts 失效。 testRecallsSafariNameReachesTheStoresRecallOnItsOwnSiteOnly |
| 576 | `c346085d` | Recall's Safari name: a live check on its own site (idea 1159) | 适配 | extension_safari_name.py (+113/−0) | 等待目标来源完成加载，再验证商店 ID、Safari 名称与隔离条件。 extension_safari_name.py |
| 577 | `80987080` | Match extension cookies cheapest test first per request (#2811) | 适配 | ExtensionFetch.swift (+101/−6) | 保留按 WebsiteDataStore 建立的 CookieSnapshot，逐项核对域名、路径、安全标志和过期时间。 testLargeCookieJarFilterFindsOneMatch |
| 578 | `fc8cab6e` | Extension cookies: only a plain name is turned away by its length (#2811 review) | 移植 | ExtensionFetch.swift (+11/−9) | testALongerNameThatLowercasesToTheHost |
| 579 | `0c7c3d3c` | An extension's side panel opens from its button over its popup (#2782) | 移植 | Extensions.swift (+36/−5) | side_panel.py |
| 580 | `2ef7fef0` | Side panel: over a private tab the extension can't see, the button is its popup's (#2782 review) | 移植 | SidePanel.swift、ExtensionShims.swift 等 3 项 (+28/−5) | side_panel.py |
| 581 | `1b3b19c9` | Extensions: NordPass stays signed in after a restart (#2779) | 移植 | ExtensionShims.swift (+91/−5) | testOnlyOneThatKeepsKeys |
| 582 | `40cd4f7f` | Extensions: a worker's clients asked for in brackets are a worker's too (#2779 review) | 移植 | ExtensionShims.swift (+9/−1) | ExtensionKeyStorageTests.swift |
| 583 | `3b295f68` | Extensions: only NordPass's background is read more closely (#2779 review) | 适配 | ExtensionShims.swift、Extensions.swift (+81/−22) | 在暂存目录准备脚本时传递扩展 ID，仅为 NordPass 启用特定后台扫描。 testAnyOtherIsReadAsBefore |
| 584 | `61447a50` | NordPass's live check waits for its first page (#2779 review) | 移植 | extension_worker_cryptokey.py (+9/−7) | extension_worker_cryptokey.py |
| 585 | `b5596b52` | Extensions: a script an extension takes back stops running on new pages | 移植 | ExtensionTakenBack.swift、Extensions.swift 等 5 项 (+442/−3) | testAScriptTakenBackIsInNoNewPage |
| 586 | `dbbc7a36` | Sidebar: a tab carried over the page and back keeps its drag (#2853) | 适配 | TabBar.swift (+110/−8) | 顶栏 tab 拖过网页后返回仍继续拖动。本次回流保留 Carried.overPage 与返回栏区续拖逻辑，StripWindow 继续提供滚动中的稳定坐标。 testFirstArcPinDoesNotStretchLooseRowsWhileHeld |
| 587 | `41801bbe` | Swipe: no Back arrow in zoomed pans, quick swipes back while loading (#2850) | 适配 | Tab.swift、Swipe.swift (+297/−41) | 保留阅读进度脚本的就绪信号，翻译仅在修饰键按下期间监听滚轮，让 WebKit 区分网页滚动和后退。 testPanWhileMagnifiedNeverShowsBack |
| 588 | `89fdd232` | Split View: the page in front stands out in the sidebar (#2856) | 适配 | SplitTabItem.swift、Design.swift 等 3 项 (+260/−33) | 分屏侧栏要突出当前前景页。本次回流按 activeID 计算 SplitTabItem/SideRow 当前页状态，不因 split left 的代表身份丢失焦点提示。 testSidebarChromeRemainsIndependentInBothLayoutsAndAppearances |
| 589 | `a04ce6b3` | Split View: the drop preview has the split's own margin and gap (from #2855) | 移植 | SplitView.swift (+146/−10) | testHintAndChosenPanesHaveTheSameRoundedOuterInset |
| 590 | `66036351` | Tabs behind the one in front: their title, address and icon are drawn together, twice a second (#2878) | 移植 | TabPace.swift、CONTRIBUTING.md 等 3 项 (+353/−4) | testTabsBehindAreToldTogetherAndHeardEachTime |
| 591 | `a90c5293` | A tab's icon as soon as the page names it, not once everything has loaded | 移植 | Icons.swift、Browser.swift (+89/−2) | icon_early.py |
| 592 | `7a7de94a` | Tab switch: only the live tab's ground glides, not the whole column or strip (#2876) | 适配 | SideIcons.swift、TabBar.swift 等 4 项 (+16/−9) | 切换 tab 只动画当前内容 ground，避免整列和 strip 每帧重绘。本次回流保留 liveLens 的 pane 运动，并在未溢出且未拖动时限定 runWidth。 |
| 593 | `2d5f9e4a` | Tab switch: rows still glide when a folded group's tab comes or goes | 适配 | Browser.swift、Side.swift 等 3 项 (+15/−0) | 折叠组成员进入或离开时，剩余行仍需 glide。本次回流保留 foldedPicks 动画触发，并用 ColumnPlan/StripPlan 稳定行位。 |
| 594 | `98e6f870` | Tab switch: a test for the rows that still glide, and its changelog line (#2876) | 移植 | FoldedPickTests.swift (+49/−0) | testOnlyAFoldedGroupMovesTheRows |
| 595 | `1a47d2b6` | Extension history calls look a page up by its key and forget a range in one batch (#2861) | 移植 | ExtensionShims.swift、History.swift (+52/−13) | testTraceAtAnAddressAndForgettingABatch |
| 596 | `0b8a723b` | history.search: a negative maxResults gives nothing rather than stopping the app | 移植 | ExtensionShims.swift (+3/−1) | enum ExtensionShims |
| 597 | `36876dad` | Clear History test: its days are counted from today, the archive keeps a month by the real clock | 移植 | ClearHistorySpanTests.swift (+6/−4) | ClearHistorySpanTests.swift |
| 598 | `a2a39e67` | Extensions removing history: untitled front pages and what is still being read go too (#2861) | 移植 | History.swift、ExtensionShims.swift (+82/−5) | testForgettingWhatTheListLeavesOut |
| 599 | `6bf7abfa` | Go to a tab that has the page: find it by the page, never a private tab, and in its space (#2864) | 移植 | OpenTab.swift、Links.swift 等 4 项 (+329/−25) | testTheSamePageWhateverItsSectionTrackingOrHostCase |
| 600 | `e03d1cd5` | Go to a tab that has the page: not one left on a sign-in page, only in the space the link goes to, and the section only to its own page (#2864) | 移植 | OpenTab.swift、Links.swift (+143/−11) | testNotTheTabAPageMovedOnFrom |
| 601 | `59fb74ba` | Extensions: a port that keeps closing at once is opened again later each time, and an extension's errors are read once a second (#2825) | 适配 | ExtensionShims.swift、Extensions.swift 等 3 项 (+359/−20) | 将端口重试逻辑接入已有的多路复用扩展脚本。 testAFailedStartIsLookedForAmongTheLatestOnly |
| 602 | `af7629eb` | Extensions: a port that waits carries what was posted as it was, whole or not at all, and an answered one waits a moment only (#2825) | 移植 | ExtensionShims.swift (+77/−5) | testWhatWaitsGoesInOrderAsItWasPostedOrNotAtAll |
| 603 | `64652ea0` | Extensions: a worker connected to an app on the Mac is kept while the connection is open (#2872) | 移植 | ExtensionNative.swift、ExtensionWorkerRecovery.swift 等 3 项 (+116/−18) | testHoldingAsksOnlyForTheWorkerThatOpenedThePort |
| 604 | `d089e3c0` | The live check that a worker isn't kept past its port to an app (#2872 review) | 移植 | native_port_idle.py (+56/−2) | native_port_idle.py |
| 605 | `53a76d7e` | Extensions: a worker hears its popup close, so Proton Pass stops saving its cache every 30 seconds (#2869) | 移植 | ExtensionShims.swift (+342/−25) | testAnExtensionPagesPortSaysGoodbyeLastWhenItsPageGoes |
| 606 | `d5a50612` | Extensions: a popup's port closed in words by its worker is slowed down like any other, and one given up while it waits stays shut (#2869 review) | 移植 | ExtensionShims.swift (+84/−10) | testAnOwnPagesPortClosedInWordsSlowsDownToo |
| 607 | `622b0557` | Extensions: a message or a port to a frame named by its number and its document arrives (#2664) | 移植 | ExtensionShims.swift (+126/−1) | extension_frame_and_document.py |
| 608 | `bde4ff91` | Extensions: a frame's number and a document that isn't in it reach nobody, nor any other framed page of the extension's (#2664 review) | 移植 | ExtensionShims.swift (+52/−7) | ExtensionPortTests.swift、extension_frame_and_document.py |
| 609 | `ecc49925` | Saved passwords: a name box that says "code" too is still a name box (#2838) | 移植 | Forms.swift (+76/−2) | testAPickFillsANameBoxThatAlsoSaysCode |
| 610 | `a2797a4c` | Saved passwords: only a code that says whose it is makes a name box, so a code sent to a user name stays a code's (#2838 review) | 移植 | Forms.swift (+35/−7) | testACodeBoxThatMentionsTheUserNameStaysOne |
| 611 | `4b3780c2` | Let YouTube finish its resume seek after an ad (#2827) | 适配 | YouTubePlayback.swift、Tab.swift (+192/−0) | 按本次运行的站点列表生成 YouTubePlayback，保留广告开关配置。 testPlayWaitsForBothEventsInEitherOrder |
| 612 | `ca82a791` | Escape puts the accounts under a sign-in box away, and only that; ↓ brings them back | 移植 | App.swift、Browser.swift 等 5 项 (+435/−26) | testEscapePutsTheListAwayAndTheNextIsThePages |
| 613 | `2c6eade7` | The accounts Escape put away can't be taken by Return either | 移植 | Browser.swift (+1/−1) | final class Browser: NSObject, ObservableObject |
| 614 | `c2ef69ec` | A page cut off before it came, or with no network for a moment, is tried again by itself | 移植 | DNSRetry.swift、Trouble.swift 等 4 项 (+196/−17) | testWhichFailuresAreTriedAgain |
| 615 | `2b9f1674` | A cut load is tried again only when seen to be a plain one, and Stop or a form sent there ends the tries (review) | 移植 | DNSRetry.swift、Tab.swift (+57/−1) | testACutLoadNobodySawAskedForIsNotSentAgain |
| 616 | `82062e6b` | An empty, untyped answer nobody asked to save is no file (#2874) | 移植 | EmptyAnswer.swift、Browser.swift 等 3 项 (+289/−11) | testNoContentIsNeverAFile |
| 617 | `e0929ff7` | Settings: Expand player on hover is a line of The column, and the budget counts every Mac's rows | 移植 | SettingsIndex.swift (+15/−9) | testExpandPlayerIsOptInAndWithinTheColumn |
| 618 | `060057a6` | Floating video: drag the line along the bottom to seek (#2875) | 移植 | Float.swift、Bench.swift 等 3 项 (+284/−15) | testAlongTheLineSeeksAndAcrossItResizes |
| 619 | `8fca5dfc` | Dragged tabs scroll the list when held at its top or bottom edge (#2879) | 适配 | EdgeScroll.swift、TabBar.swift (+279/−1) | 顶栏拖动到边缘时需滚动内容。本次回流的 Carried 使用 EdgeScroll.shared.shift 与 begin/end 生命周期，并保留 fork 的横向虚拟窗口。 testTheEdgesScrollFasterTheCloserTheHand |
| 620 | `4ce88dd6` | Edge scrolling stops once the button is up, whoever missed it (#2879 review) | 移植 | EdgeScroll.swift (+3/−0) | final class EdgeScroll: NSObject |
| 621 | `db6d8b78` | Search 1.0.31 | 移植 | WhatsNew.swift、VERSION (+57/−7) | enum WhatsNew |
| 622 | `b777b1d6` | Optional: the next meeting's countdown on a pinned calendar (#2719) | 适配 | Meetings.swift、Settings.swift 等 11 项 (+726/−10) | 日历 pin 的下一会议倒计时只属于启用 glance 的预览。本次回流由 PinPreview 传 meeting，并按 Meetings.shows 决定展示，不把会议文字加到普通 tab 行。 testNoEventsIsNil |
| 623 | `92ae8dfb` | The meeting countdown runs only while a calendar square is there (#2719 review) | 适配 | Meetings.swift、UnreadBadge.swift 等 5 项 (+243/−22) | 侧栏和固定标签预览都用 Meetings.shows(on:in:) 判断日历入口是否可见，入口消失时停止倒计时。 testOnlyAWebAddressIsACalendar |
