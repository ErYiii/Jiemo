# dmgbuild 配置：由 scripts/release.sh 调用，不需要单独运行
#
# dmgbuild 直接生成窗口布局（.DS_Store），不依赖访达和 AppleScript，
# 结果每次一致，也能在 CI 等无图形会话的环境中运行。
# 坐标与 scripts/generate-dmg-background.swift 的背景图一一对应。
import os.path

app = defines["app"]
app_name = os.path.basename(app)

format = "ULFO"            # LZFSE 压缩，macOS 10.11+ 均可打开
filesystem = "HFS+"

files = [app]
symlinks = {"Applications": "/Applications"}
# 不使用 hide_extensions：它会给 App 包写入 com.apple.FinderInfo，
# 用户拖进「应用程序」后签名严格校验失败（resource fork, Finder information … not allowed）

icon = defines["volume_icon"]
# 同目录下的 background@2x.png 会被自动合成为多分辨率 TIFF
background = defines["background"]

window_rect = ((200, 120), (660, 400))
default_view = "icon-view"
show_status_bar = False
show_tab_view = False
show_toolbar = False
show_pathbar = False
show_sidebar = False
show_icon_preview = False

include_icon_view_settings = True
include_list_view_settings = False
arrange_by = None
icon_size = 112
text_size = 13
label_pos = "bottom"
icon_locations = {
    app_name: (170, 190),
    "Applications": (490, 190),
}
