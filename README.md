<p align="center"><img src="assets/icon.png" width="96" alt=""></p>

# All Dictionaries

A [Tinycast](https://tinycast.dev) / [Raycast](https://raycast.com) extension that looks a word up in **every dictionary you enabled in macOS Dictionary** at once, the way Raycast's built-in Dictionary does: Oxford English–Chinese, New Oxford American Dictionary, the thesaurus, 现代汉语规范词典 and so on, each in its own section.

一个 Tinycast / Raycast 扩展：同时查询 macOS“词典”App 里启用的所有词典，每本词典单独一组显示释义。

![Screenshot](media/screenshot.png)

## 功能

- **多词典释义**：你在“词典”App 的设置里勾选了哪些词典，就显示哪些，顺序也和那里一致。
- **好读的排版**：词头、音标、词性、带序号的义项分层显示，例句放在灰色引用块里，短语和词源单独成节。
- **查询快**：一次查询大约 0.05 秒，结果直接从词典数据转换，不经过网页渲染。
- **划词查询**：给“Define Word”设置一个快捷键，选中文字后按快捷键就能直接查。
- **朗读**：⌘P 读美音（中文词读中文），⌘⇧P 读英音，用系统里音质最好的语音。
- **操作**：复制释义、粘贴释义、⌘O 在“词典”App 中打开、⌘⇧C 复制单词。

## 安装

### Tinycast

设置 → Extensions → Install → **Install from GitHub**，输入：

```
cyNew/tinycast-all-dictionaries
```

安装需要本机有 Node 和一个包管理器（pnpm、Bun、Yarn 或 npm 都行）。

### Raycast

```sh
git clone https://github.com/cyNew/tinycast-all-dictionaries.git
cd tinycast-all-dictionaries
npm install
npm run dev
```

## 划词查询

1. 设置快捷键：在 Tinycast 设置 → Extensions 里点开 All Dictionaries，在 Define Word 旁边录制一个快捷键（Raycast 在 Settings → Extensions 里设）。
2. 选中一个词，按下快捷键。

选中的文字是通过 macOS 辅助功能接口读取的，所以要给 Tinycast（或 Raycast）开启辅助功能权限。Chrome 等 Chromium 系浏览器默认不向辅助功能接口提供网页内容，在这些浏览器里可能读不到选区；这时打开的是空搜索框，手动输入即可。

## 朗读的语音

macOS 的词典不带录音，朗读用的是系统语音合成。想要更自然的发音，可以在 系统设置 → 辅助功能 → 朗读内容 → 系统语音 → 管理语音 中下载“增强”或“高音质”的英语和普通话语音，扩展会自动选用。

## 工作原理

`helper/dict-lookup.swift` 是一个小的 Swift 程序：

- 用 DictionaryServices 的私有接口（`DCSGetActiveDictionaries`、`DCSCopyRecordsForSearchString`、`DCSRecordCopyData`）逐本词典查词，拿到每个词条的 XHTML；
- 按 Apple 词典通用的结构类名（`x_xh0`、`x_xd*`、`x_xo*`、`hw`、`ph`、`pos`、`sn`、`df`、`ex`、`trans` 等）把 XHTML 转成 Markdown；
- 用 AVSpeechSynthesizer 朗读。

扩展本身（`src/lookup.tsx`）调用这个程序，并把结果显示成列表加详情。

由于 Tinycast 和 Raycast 安装扩展时只运行 `ray build`、不会编译 Swift，编译好的通用二进制（Apple 芯片 + Intel）`assets/dict-lookup` 直接提交在仓库里。

## 开发

```sh
npm install
npm run build:helper   # 修改了 helper/dict-lookup.swift 后重新编译通用二进制
npm run build          # 生成 dist/
```

需要 macOS 14 或更新版本，以及 Xcode 命令行工具（编译 helper 时）。

## 说明

- 使用了 macOS 未公开的 DictionaryServices 接口，未来的系统更新可能让它失效。
- 排版规则针对 Apple 自带的 Oxford 系列和汉语词典调过；结构差异很大的第三方词典可能显示得不够整齐。

## 许可证

[MIT](LICENSE)
