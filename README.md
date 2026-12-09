# AppDeck

macOS 菜单栏应用启动台，替代 macOS 26 移除的 Launchpad，把应用分组控制权拿回来。

## 功能
- 常驻菜单栏，点击展开面板，点击外部自动关闭
- 自动扫描 `/Applications` 和 `~/Applications` 下的应用
- 自由建分组，拖拽图标到分组标签归类
- 拼音首字母搜索（`fs` → 飞书）
- 点击启动应用
- 布局持久化，支持备份导出/导入
- 开机启动、全局快捷键（默认 ⌥ Space）、刘海避让、双面板模式
- 面板顶部天气动画（Lottie）

## 编译要求
- Apple Silicon Mac（当前按 arm64 编译；Intel 需改 `build.sh` 的 target）
- macOS 13.0 及以上
- 联网一次（首次编译需拉取 Lottie 依赖）
- Xcode Command Line Tools（提供 `swift` 命令）

## 重新构建
```bash
./build.sh      # 编译 → AppDeck.app → 签名
./install.sh    # 复制到 /Applications → 重新签名 → 启动
```

## 恢复你的应用分组
1. 打开 Finder → 顶部菜单「前往」→「前往文件夹」，粘贴：
   `~/Library/Application Support/AppDeck/`
2. 把本仓库 `我的应用分组/layout.json` 拷进去覆盖同名文件
3. 重启 AppDeck

## 文件说明
| 文件 | 作用 |
|---|---|
| `main.swift` | 全部源码（模型/存储/扫描/界面/菜单栏/入口） |
| `makeicon.swift` | 图标生成脚本 |
| `Info.plist` | App 配置（LSUIElement=true → 纯菜单栏应用） |
| `build.sh` / `install.sh` | 编译打包 / 安装启动 |
| `Resources/WeatherLottie/` | 天气动画资源 |
| `cert/` | 签名证书（仅公钥；私钥不在仓库里） |
| `使用说明.md` | 用户操作指南 |

## 注意
- 签名私钥未上传（安全考虑）。换机后 `build.sh` 会自动回退到 ad-hoc 签名，功能不受影响，可能需重新授权辅助功能权限。
- `.build` 编译缓存未上传（579MB 临时产物，可随时重建）。
