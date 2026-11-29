#!/bin/bash
set -e

SRC="$GITHUB_WORKSPACE/custom"
DTS_DIR="target/linux/mediatek/dts"
MK="target/linux/mediatek/image/filogic.mk"
NET="target/linux/mediatek/filogic/base-files/etc/board.d/02_network"


sed -i 's/192.168.1.1/192.168.6.1/g' package/base-files/files/bin/config_generate
sed -i 's/ImmortalWrt/FZSWrt/g' package/base-files/files/bin/config_generate

if [ -f feeds/luci/collections/luci/Makefile ]; then
    sed -i 's/luci-theme-argon/luci-theme-bootstrap/g' feeds/luci/collections/luci/Makefile
fi


mkdir -p "$DTS_DIR"
cp "$SRC/d.txt" "$DTS_DIR/mt7981b-fzs-5gcpe-p5.dts"


grep -q "define Device/fzs_5gcpe-p5" "$MK" || cat "$SRC/f.txt" >> "$MK"


python3 - "$SRC/n.txt" "$NET" <<'PY'
import sys, re
frag, target = sys.argv[1], sys.argv[2]

lines = [l.rstrip() for l in open(frag).read().splitlines() if l.strip()]
if not lines[0].startswith("\t"):
    lines[0] = "\t" + lines[0].lstrip()
    lines[1:] = ["\t\t" + l.lstrip() for l in lines[1:]]
block = "".join(l + "\n" for l in lines)
s = open(target).read()
if "fzs,5gcpe-p5)" not in s:
    start = s.index("mediatek_setup_interfaces()")
    end = s.index("\tesac", start)          # 本函数 case 的结束
    # 必须插在默认分支 \t*) 之前。若插在 esac 之前，*) 会先命中所有
    # 未匹配机型，新增的 fzs,5gcpe-p5) 分支永远不可达，机器会被
    # 兜底配成 "lan1 lan2 lan3 lan4" wan，导致 LAN 起不来、拿不到 IP。
    m = re.search(r"^[ \t]*\*\)[ \t]*$", s[start:end], re.M)
    if not m:
        sys.exit("[p5] cannot locate default '*)' branch in 02_network")
    pos = start + m.start()
    out = s[:pos] + block + s[pos:]
    # 写入前自检：新分支在 *) 之前，且 *) 仍存在于其后
    i_new = out.index("fzs,5gcpe-p5)")
    i_def = out.find("\t*)", i_new)
    if i_def < 0:
        sys.exit("[p5] injection order check failed: '*)' not after new branch")
    open(target, "w").write(out)
    print("[p5] 02_network: branch inserted before default '*)'")
PY
chmod +x "$NET"
sh -n "$NET" || { echo "[p5] 02_network syntax check failed" >&2; exit 1; }

echo "[p5] injected from $SRC : dts + filogic.mk + 02_network"



# =====================================================================
# 用 openwrt-sonic-fullcone 替换 ImmortalWrt 25.12 自带的 fullconenat
# 本文件之外不改仓库任何文件；以下动作都发生在云编译时的源码树/工作区。
#
# 排障开关：把下面一行的 1 改成 0，本脚本就等价于仓库原版 diy.sh
# （只做 P5 机型注入，完全不碰 fullcone）。刷一版基线固件对比：
#   - 基线也起不来 -> 问题在这个仓库的机型注入 / workflow / 刷机方式，
#     与 sonic 无关，不要再在 fullcone 上找原因；
#   - 基线能起来、加了 sonic 才起不来 -> 才是 sonic 引入的，看串口日志。
# workflow 的 env 里也能加 SONIC=0 覆盖，无需改文件。
# =====================================================================
SONIC="${SONIC:-1}"
if [ "$SONIC" != "1" ]; then
    echo "[sonic] disabled (SONIC=$SONIC) — stock P5 injection only"
    exit 0
fi

SONIC_REPO="https://github.com/mufeng05/openwrt-sonic-fullcone.git"
SONIC_TMP="$(mktemp -d)"
trap 'rm -rf "$SONIC_TMP"' EXIT

echo "[sonic] clone openwrt-sonic-fullcone ..."
git clone --depth 1 --single-branch "$SONIC_REPO" "$SONIC_TMP/sonic"
S="$SONIC_TMP/sonic"

# ---- 1. 删除 ImmortalWrt 自带的 fullconenat --------------------------
echo "[sonic] remove built-in fullconenat ..."
rm -rf package/network/utils/fullconenat \
       package/network/utils/fullconenat-nft
rm -f package/network/config/firewall4/patches/001-firewall4-add-support-for-fullcone-nat.patch \
      package/network/config/firewall/patches/fullconenat.patch \
      package/libs/libnftnl/patches/001-libnftnl-add-fullcone-expression-support.patch \
      package/network/utils/nftables/patches/002-nftables-add-fullcone-expression-support.patch

# firewall4 / firewall 原本依赖已删除的 kmod-nft-fullcone、iptables-mod-fullconenat
python3 - <<'PY'
import pathlib

# firewall4：依赖与其他项同一行，直接删词
p = pathlib.Path("package/network/config/firewall4/Makefile")
s = p.read_text()
if " +kmod-nft-fullcone" in s:
    p.write_text(s.replace(" +kmod-nft-fullcone", ""))
    print("[sonic] firewall4: dropped +kmod-nft-fullcone")

# firewall(fw3)：该依赖独占一行，删整行并去掉上一行的续行符
p = pathlib.Path("package/network/config/firewall/Makefile")
s = p.read_text()
if "+iptables-mod-fullconenat" in s:
    out = []
    for line in s.splitlines(True):
        if "+iptables-mod-fullconenat" in line:
            if out and out[-1].rstrip().endswith("\\"):
                out[-1] = out[-1].rstrip()[:-1].rstrip() + "\n"
            continue
        out.append(line)
    p.write_text("".join(out))
    print("[sonic] firewall: dropped +iptables-mod-fullconenat")
PY

# 0.config 里被旧依赖自动选中的 kmod-nft-fullcone 已不存在；
# 仅清理本次构建工作区的副本，仓库内的 custom/0.config 不变。
# 用 Python 原地改写而非 sed -i，避免部分 runner 上的属主/权限告警。
CFG="$GITHUB_WORKSPACE/custom/0.config"
python3 - "$CFG" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
if p.is_file():
    s = p.read_text()
    n = s.replace("CONFIG_PACKAGE_kmod-nft-fullcone=y",
                  "# CONFIG_PACKAGE_kmod-nft-fullcone is not set")
    if n != s:
        p.write_text(n)
        print("[sonic] 0.config: stale kmod-nft-fullcone cleared")
PY

# ---- 2. 落地 sonic 补丁 ----------------------------------------------
# 不叠加 sonic 的 LuCI 补丁：ImmortalWrt 的 luci fork 已在 zones.js 里自带
# fullcone 全局开关，两者改同一文件会冲突；默认开启由下面的 uci-defaults
# 完成，不依赖 LuCI 界面。
echo "[sonic] apply patches ..."
KVERS=""
for f in include/kernel-[0-9]*; do
    if [ -f "$f" ]; then
        KVERS="$KVERS $(basename "$f" | sed 's/kernel-//')"
    fi
done
if [ -z "$KVERS" ]; then
    for f in target/linux/generic/kernel-[0-9]*; do
        if [ -f "$f" ]; then
            KVERS="$KVERS $(basename "$f" | sed 's/kernel-//')"
        fi
    done
fi
[ -n "$KVERS" ] || { echo "[sonic] kernel version not detected" >&2; exit 1; }

for kv in $KVERS; do
    HACK="target/linux/generic/hack-$kv"
    [ -d "$HACK" ] || continue
    cp -f "$S"/kernel/984-add-sonic-fullcone-support.patch          "$HACK/"
    cp -f "$S"/kernel/985-add-sonic-fullcone-to-ipt.patch            "$HACK/"
    cp -f "$S"/kernel/986-add-sonic-fullcone-to-nft.patch            "$HACK/"
    cp -f "$S"/kernel/987-sonic-fullcone-fix-races-and-drops.patch   "$HACK/"
    echo "[sonic] kernel hack-$kv : 984/985/986/987"
done

mkdir -p package/network/utils/iptables/patches \
         package/libs/libnftnl/patches \
         package/network/utils/nftables/patches \
         package/network/config/firewall4/patches \
         package/network/config/firewall/patches

cp -f "$S"/patches/iptables/901-sonic-fullcone.patch \
      package/network/utils/iptables/patches/
cp -f "$S"/patches/libnftnl/001-libnftnl-add-fullcone-expression-support.patch \
      package/libs/libnftnl/patches/
cp -f "$S"/patches/nftables/002-nftables-add-fullcone-expression-support.patch \
      package/network/utils/nftables/patches/
cp -f "$S"/patches/nftables/003-nftables-handle-fullcone-in-json-parser-and-optimizer.patch \
      package/network/utils/nftables/patches/
cp -f "$S"/firewall/firewall4/001-sonic-fullcone.patch \
      package/network/config/firewall4/patches/
cp -f "$S"/firewall/firewall3/001-sonic-fullcone.patch \
      package/network/config/firewall/patches/

# 关键点：ImmortalWrt 自带的 001-firewall4-add-support-for-fullcone-nat.patch
# 不只是一份 fullcone 补丁，它还往 root/etc/config/firewall 的 defaults 段
# 写死了这四行基线默认值：
#     option flow_offloading      1   （软件加速 SFO，即 flow_offloading_sw）
#     option flow_offloading_hw   1   （硬件加速 HFO，MTK 上联动 PPE / WED）
#     option fullcone             1
#     option fullcone6            0
# 而 fw4 上游原生配置里这些行一个都没有，fw4.uc 里两个 offload 选项的
# 默认值都是 "0"。所以「删掉自带补丁换 sonic」如果不把前两行补回来，
# 等于顺手把 SFO / HFO / WED 全关了——这是上一版的错误，必须修。
#
# sonic 的 fw4 补丁只改 ruleset.uc / zone-fullcone.uc / fw4.uc，不碰
# root/etc/config/firewall。补一个 002（排在 001 之后应用，上下文就是
# 原生配置）把这些默认值原样写回，并换成 sonic 的两级开关：
# defaults.fullcone=1（全局总闸）+ wan zone 的 option fullcone 1。
# fullcone6 不写：sonic 从 zone.fullcone 派生 zone.fullcone6，defaults 里
# 没有 fullcone6 这个 option，写了只会被 fw4 当未知项警告。
# 这样编译期就定了，不依赖首启任何脚本。
#
# 另外显式列出 fullcone_proto 的 5 个协议。sonic 的语义是「留空 = 全部」，
# 留空时规则本来就是 tcp/udp/33/132/136 五个（见 README），但 LuCI 的
# MultiValue 在留空时只显示 placeholder，看起来像没启用。写成 5 行 list
# 后界面 5 个框都勾上，规则完全等价（fw4.parse_protocol 的 default 分支
# 会原样保留 udplite/sctp/dccp 名字，再由 l4proto 转成协议号）。
cat > package/network/config/firewall4/patches/002-sonic-fullcone-default-on.patch <<'PATCH'
From: local
Subject: [PATCH] firewall4: keep SFO/HFO defaults and enable SONiC fullcone

ImmortalWrt ships 001-firewall4-add-support-for-fullcone-nat.patch which
writes flow_offloading=1, flow_offloading_hw=1, fullcone=1, fullcone6=0
into root/etc/config/firewall. Removing that patch to switch to SONiC
fullcone would otherwise drop those defaults (fw4 upstream defaults
both offload options to 0), disabling HFO and WED.

Restore SFO/HFO verbatim, drop fullcone6 (SONiC derives zone.fullcone6
from zone.fullcone and does not parse a defaults.fullcone6 option), and
add the SONiC two-level gate. fullcone_proto lists all five protocols so
LuCI shows them checked; equivalent to leaving the list empty.

--- a/root/etc/config/firewall
+++ b/root/etc/config/firewall
@@ -3,6 +3,9 @@
 	option input		REJECT
 	option output		ACCEPT
 	option forward		REJECT
+	option flow_offloading	1
+	option flow_offloading_hw	1
+	option fullcone		1
 # Uncomment this line to disable ipv6 rules
 #	option disable_ipv6	1
 
@@ -21,6 +24,12 @@
 	option output		ACCEPT
 	option forward		DROP
 	option masq		1
+	option fullcone		1
+	list fullcone_proto 'tcp'
+	list fullcone_proto 'udp'
+	list fullcone_proto 'udplite'
+	list fullcone_proto 'sctp'
+	list fullcone_proto 'dccp'
 	option mtu_fix		1
 
 config forwarding
PATCH

# ---- 2b. LuCI 界面：sonic fullcone 总开关 + 5 协议选择 -----------------
# 根因：ImmortalWrt 的 zones.js 把 fullcone 开关包在
#     if (L.hasSystemFeature('fullcone')) { ... }
# 里。这个 feature 由 rpcd 探测「独立的 kmod-nft-fullcone」得出；sonic 把
# fullcone 表达式编进 nft_masq.ko，没有独立模块，探测失败 → 整块被隐藏
# （里面还带一个 sonic 不认的 fullcone6）。所以单纯叠加 sonic 官方 LuCI
# 补丁不够，必须先移除这段条件块。下面这份适配补丁做三件事：
#   1. 无条件的 sonic 全局总开关（替换条件块，去掉 fullcone6）
#   2. zone 编辑页的 "Fullcone NAT" 复选框（仅 masq=1 时显示）
#   3. 高级标签的 "Fullcone protocols" 五协议多选
#
# 时序难点：workflow 里 ./diy.sh 在 ./scripts/feeds update -a 之前执行，
# feeds/luci 此时还不存在；直接把补丁预置进去会被 update 的 git clone
# 覆盖。做法：clone luci 到独立目录 .sonic-luci，把 feeds.conf.default
# 的 luci 行改成 src-link 指向它。feeds update -a 对 src-link 只做
# 「rm -rf feeds/luci + ln -s」，绝不改动源目录；feeds install -a 照常
# 建立符号链接，OpenWrt 构建时自动应用包目录下 patches/*.patch。
LUCI_LOCAL="$(pwd)/.sonic-luci"
if [ ! -d "$LUCI_LOCAL/.git" ]; then
    echo "[sonic] clone luci feed for firewall UI ..."
    git clone --depth 1 --single-branch -b openwrt-25.12 \
        https://github.com/immortalwrt/luci.git "$LUCI_LOCAL"
fi

LUCI_FW="$LUCI_LOCAL/applications/luci-app-firewall"
ZONES_JS="$LUCI_FW/htdocs/luci-static/resources/view/firewall/zones.js"
[ -f "$ZONES_JS" ] || { echo "[sonic] luci zones.js not found" >&2; exit 1; }

# 与原 diy.sh 顶部一致：主题换 bootstrap（clone 之后文件才存在）
if [ -f "$LUCI_LOCAL/collections/luci/Makefile" ]; then
    sed -i 's/luci-theme-argon/luci-theme-bootstrap/g' "$LUCI_LOCAL/collections/luci/Makefile"
fi

mkdir -p "$LUCI_FW/patches"
cat > "$LUCI_FW/patches/001-add-fullcone-options.patch" <<'LUCI_PATCH'
From: openwrt-sonic-fullcone contributors (adapted for ImmortalWrt)
Subject: [PATCH] luci-app-firewall: add SONiC fullcone NAT options

ImmortalWrt gates its fullcone switch behind L.hasSystemFeature('fullcone'),
which is derived from a standalone kmod-nft-fullcone. SONiC fullcone lives in
nft_masq.ko, so the feature probe fails and the whole block (including the
unsupported fullcone6 option) is hidden. Replace it with an unconditional
SONiC global gate and add per-zone fullcone plus a five-protocol selector.

--- a/htdocs/luci-static/resources/view/firewall/zones.js
+++ b/htdocs/luci-static/resources/view/firewall/zones.js
@@ -55,11 +55,11 @@
 		};
 
 		o = s.option(form.Flag, 'drop_invalid', _('Drop invalid packets'));
-		if (L.hasSystemFeature('fullcone')) {
-			o = s.option(form.Flag, 'fullcone', _('Enable FullCone NAT'));
-			if (fw4)
-				o = s.option(form.Flag, 'fullcone6', _('Enable FullCone NAT6'));
-		}
+		o = s.option(form.Flag, 'fullcone', _('Fullcone NAT'),
+			_('Global gate for SONiC-style fullcone NAT. When enabled, each zone can individually activate fullcone in its settings.'));
+		o.default = '0';
+		o.rmempty = true;
+		o.optional = true;
 
 		let p = [
 			s.option(form.ListValue, 'input', _('Input')),
@@ -181,6 +181,12 @@
 			return null;
 		};
 
+		o = s.taboption('general', form.Flag, 'fullcone', _('Fullcone NAT'),
+			_('Enable fullcone NAT for this zone. Requires the global Fullcone NAT gate to be enabled in General Settings. ' +
+			  'Use "Fullcone protocols" in Advanced Settings to restrict scope.'));
+		o.editable = true;
+		o.depends('masq', '1');
+
 		o = s.taboption('general', form.Flag, 'mtu_fix', _('MSS clamping'));
 		o.modalonly = true;
 
@@ -283,6 +289,25 @@
 		o.placeholder = '0.0.0.0/0';
 		o.modalonly = true;
 
+		o = s.taboption('advanced', form.MultiValue, 'fullcone_proto',
+			_('Fullcone protocols'),
+			_('Restrict fullcone NAT to these protocols; when empty, all of them use fullcone. ' +
+			  'Other protocols always use ordinary masquerading. ' +
+			  'UDP-Lite, SCTP and DCCP also need kernel connection tracking support, which OpenWrt does not enable by default. ' +
+			  'Recommended: select only UDP for gaming/P2P use cases.') +
+			' 默认：TCP / UDP / UDP-Lite / SCTP / DCCP 五个协议全部启用。');
+		o.value('tcp', _('TCP'));
+		o.value('udp', _('UDP'));
+		o.value('udplite', _('UDP-Lite'));
+		o.value('sctp', _('SCTP'));
+		o.value('dccp', _('DCCP'));
+		o.depends('fullcone', '1');
+		o.modalonly = true;
+		o.optional = true;
+		o.placeholder = _('All of the above');
+		o.display_size = 5;
+		o.delimiter = ' ';
+
 		o = s.taboption('conntrack', form.Flag, 'masq_allow_invalid', _('Allow "invalid" traffic'), _('Do not install extra rules to reject forwarded traffic with conntrack state <em>invalid</em>. This may be required for complex asymmetric route setups.'));
 		o.modalonly = true;
 
LUCI_PATCH

# 中文翻译：po 不进 build_dir，quilt 补丁对它无效，直接追加（幂等）
ZH_PO="$LUCI_FW/po/zh_Hans/firewall.po"
if [ -f "$ZH_PO" ]; then
    sed -i '/^# BEGIN openwrt-sonic-fullcone$/,/^# END openwrt-sonic-fullcone$/d' "$ZH_PO"
    cat >> "$ZH_PO" <<'PO'
# BEGIN openwrt-sonic-fullcone
msgid "Fullcone NAT"
msgstr "全锥形 NAT"

msgid "Global gate for SONiC-style fullcone NAT. When enabled, each zone can individually activate fullcone in its settings."
msgstr "SONiC 全锥形 NAT 全局总开关。开启后，每个区域可在各自设置中单独启用全锥形 NAT。"

msgid "Enable fullcone NAT for this zone. Requires the global Fullcone NAT gate to be enabled in General Settings. Use \"Fullcone protocols\" in Advanced Settings to restrict scope."
msgstr "为此区域启用全锥形 NAT。需要在常规设置中开启全局全锥形 NAT 总开关。可在高级设置中通过「全锥形协议」限制范围。"

msgid "Fullcone protocols"
msgstr "全锥形协议"

msgid "Restrict fullcone NAT to these protocols; when empty, all of them use fullcone. Other protocols always use ordinary masquerading. UDP-Lite, SCTP and DCCP also need kernel connection tracking support, which OpenWrt does not enable by default. Recommended: select only UDP for gaming/P2P use cases."
msgstr "仅对所选协议使用全锥形 NAT，留空则以上协议全部使用。其他协议始终使用普通的 IP 动态伪装。UDP-Lite、SCTP 和 DCCP 还需要内核为其开启连接跟踪，OpenWrt 默认未开启。建议：游戏和 P2P 场景下仅选择 UDP。"

msgid "All of the above"
msgstr "以上全部"
# END openwrt-sonic-fullcone
PO
fi

# feeds 指向本地目录，避免 update 覆盖补丁
python3 - "$LUCI_LOCAL" <<'PY'
import pathlib, sys
p = pathlib.Path("feeds.conf.default")
out = []
for line in p.read_text().splitlines():
    if line.startswith("src-git luci ") or line.startswith("src-link luci "):
        out.append("src-link luci " + sys.argv[1])
    else:
        out.append(line)
p.write_text("\n".join(out) + "\n")
print("[sonic] feeds.conf.default: luci -> src-link")
PY

# 自检：补丁确实能打到当前这份 zones.js（只 dry-run，不改源文件，
# 保持 git 工作区干净，供后续 feeds 处理）
( cd "$LUCI_FW" && patch -p1 --dry-run --batch --fuzz=2 \
    -i patches/001-add-fullcone-options.patch ) || {
    echo "[sonic] LuCI patch does not apply to zones.js" >&2; exit 1; }
echo "[sonic] LuCI: global gate + zone switch + 5-protocol selector ready"

# libnftnl 补丁改了 src/Makefile.am，需要 autoreconf（ImmortalWrt 已带则跳过）
python3 - <<'PY'
import pathlib
p = pathlib.Path("package/libs/libnftnl/Makefile")
s = p.read_text()
if "PKG_FIXUP:=autoreconf" not in s:
    s = s.replace("include $(INCLUDE_DIR)/package.mk",
                  "PKG_FIXUP:=autoreconf\n\ninclude $(INCLUDE_DIR)/package.mk", 1)
    p.write_text(s)
    print("[sonic] libnftnl: PKG_FIXUP:=autoreconf added")
PY

# ---- 3. 默认开启 sonic fullcone（双保险）------------------------------
# 主路径是上面那个 002 补丁：编译期把「SFO/HFO 默认开启」和 sonic 两级
# 开关一起写进镜像里的 /etc/config/firewall，开机即生效，不依赖首启脚本。
#
# 下面这份 uci-defaults 只是兜底：刷机保留旧配置、或者旧固件里硬件加速
# 曾被关掉时，首启再写一次（幂等）。由 /etc/init.d/boot (START=10) 执行，
# 早于 firewall4 (START=19)，且 kmodloader 已加载 nft_masq.ko，fw4 的
# nft_try_fullcone() / nft_try_hw_offload() 探测都能通过。
#
# 三者与 sonic fullcone 的关系（保持默认开启，不关闭）：
#   - SFO / HFO 只加速「已建立」的 flow。外部主动连入是新 flow，首包
#     必然走软件路径经过 dstnat fullcone 规则，反查 nat_by_manip_src 正常；
#     sonic README 也只提醒「已加速的旧连接会沿用旧 NAT 行为，测试前重启
#     路由器」，并不要求关闭硬件加速。
#   - WED 不是 UCI 字段，是 MTK 上由 HFO 联动的 mt7915e wed_enable 模块
#     参数；diy.sh 不碰 /etc/modules.conf，恢复 HFO 即恢复这条链路。
#   - 刷机后建议断电重启一次，让 PPE / conntrack 里的旧映射清空。
#
# sonic fw4 是两级开关：defaults.fullcone=1 全局总闸 + 每个 masq zone
# 单独 option fullcone 1，缺一不可。
# 不改 fw3 的 package/network/config/firewall/files/firewall.config ——
# 该包未编进固件（0.config 里 firewall4=y），改它不会进镜像。
mkdir -p package/base-files/files/etc/uci-defaults
cat > package/base-files/files/etc/uci-defaults/99-sonic-fullcone <<'EOF'
#!/bin/sh
# Enable SONiC fullcone NAT by default (runs once, sourced by boot).
# Never disable offloading here: SFO/HFO/WED are stock defaults on this
# platform. Returning 0 makes boot remove this script after applying it.
[ -f /etc/config/firewall ] || exit 0

# 保持基线：软件加速 flow_offloading、硬件加速 flow_offloading_hw
# 默认开启（WED 由 HFO 联动，无独立 UCI 项，这里不碰）。
uci -q set 'firewall.@defaults[0].flow_offloading=1'
uci -q set 'firewall.@defaults[0].flow_offloading_hw=1'

# sonic 全局总闸
uci -q set 'firewall.@defaults[0].fullcone=1'

# 逐个给开启 masq 的 zone 补上 zone 级开关（默认即 wan）。
i=0
while uci -q get "firewall.@zone[$i]" >/dev/null 2>&1; do
    if [ "$(uci -q get "firewall.@zone[$i].masq")" = "1" ]; then
        uci -q set "firewall.@zone[$i].fullcone=1"
    fi
    i=$((i + 1))
done
uci -q commit firewall
exit 0
EOF
chmod +x package/base-files/files/etc/uci-defaults/99-sonic-fullcone

# ---- 4. 自检 ----------------------------------------------------------
OK=0
for kv in $KVERS; do
    if [ -f "target/linux/generic/hack-$kv/984-add-sonic-fullcone-support.patch" ]; then
        OK=1
    fi
done
[ "$OK" = 1 ] || { echo "[sonic] kernel patches missing" >&2; exit 1; }
for f in \
    package/network/config/firewall4/patches/001-sonic-fullcone.patch \
    package/network/config/firewall4/patches/002-sonic-fullcone-default-on.patch \
    package/network/config/firewall/patches/001-sonic-fullcone.patch \
    package/network/utils/nftables/patches/003-nftables-handle-fullcone-in-json-parser-and-optimizer.patch \
    package/base-files/files/etc/uci-defaults/99-sonic-fullcone ; do
    [ -f "$f" ] || { echo "[sonic] missing $f" >&2; exit 1; }
done

# 编译期补丁：sonic 两级开关 + SFO/HFO 默认开启必须齐，且不得引入 fullcone6
FW4CFG=package/network/config/firewall4/patches/002-sonic-fullcone-default-on.patch
grep -qF '+	option fullcone		1' "$FW4CFG" || { echo "[sonic] 002 patch missing fullcone lines" >&2; exit 1; }
[ "$(grep -cF '+	option fullcone		1' "$FW4CFG")" = 2 ] || { echo "[sonic] 002 patch needs both gates" >&2; exit 1; }
grep -qF 'option flow_offloading	1' "$FW4CFG" || { echo "[sonic] 002 patch missing SFO default" >&2; exit 1; }
grep -qF 'option flow_offloading_hw	1' "$FW4CFG" || { echo "[sonic] 002 patch missing HFO/WED default" >&2; exit 1; }
if grep -qF 'option fullcone6' "$FW4CFG"; then echo "[sonic] 002 patch must not add fullcone6" >&2; exit 1; fi
# 5 个协议必须显式列出，LuCI 才会显示 5 个勾选（留空虽等价但看不出来）
for p in tcp udp udplite sctp dccp; do
    grep -qF "+	list fullcone_proto '$p'" "$FW4CFG" || {
        echo "[sonic] 002 patch missing fullcone_proto $p" >&2; exit 1; }
done
[ ! -e package/network/utils/fullconenat ] || { echo "[sonic] built-in fullconenat still present" >&2; exit 1; }
[ ! -e package/network/utils/fullconenat-nft ] || { echo "[sonic] built-in fullconenat-nft still present" >&2; exit 1; }

# LuCI 界面：总开关必须无条件显示、zone 开关与 5 协议控件齐备
LP="$LUCI_FW/patches/001-add-fullcone-options.patch"
[ -f "$LP" ] || { echo "[sonic] missing LuCI patch" >&2; exit 1; }
grep -qF "hasSystemFeature('fullcone')" "$LP" || { echo "[sonic] LuCI patch must remove feature gate" >&2; exit 1; }
grep -qF "form.Flag, 'fullcone', _('Fullcone NAT')" "$LP" || { echo "[sonic] LuCI patch missing global gate" >&2; exit 1; }
grep -qF "s.taboption('general', form.Flag, 'fullcone'" "$LP" || { echo "[sonic] LuCI patch missing zone switch" >&2; exit 1; }
grep -qF "form.MultiValue, 'fullcone_proto'" "$LP" || { echo "[sonic] LuCI patch missing protocol selector" >&2; exit 1; }
for p in tcp udp udplite sctp dccp; do
    grep -qF "o.value('$p'" "$LP" || { echo "[sonic] LuCI patch missing protocol $p" >&2; exit 1; }
done
# 只看 '+' 新增行：补丁里 '-' 删除行本身含有旧的 fullcone6，不能误判
if grep -qE "^\+.*'fullcone6'" "$LP"; then echo "[sonic] LuCI patch must not add fullcone6" >&2; exit 1; fi
grep -q '^src-link luci ' feeds.conf.default || { echo "[sonic] luci feed not pinned to local src-link" >&2; exit 1; }
[ -f "$ZH_PO" ] && grep -qF '# BEGIN openwrt-sonic-fullcone' "$ZH_PO" || {
    echo "[sonic] missing zh_Hans fullcone translations" >&2; exit 1; }

# 默认开启必须同时具备两级开关，且不得关闭 offload/WED
UCID=package/base-files/files/etc/uci-defaults/99-sonic-fullcone
grep -qF 'firewall.@defaults[0].fullcone=1' "$UCID" || { echo "[sonic] uci-defaults missing global gate" >&2; exit 1; }
grep -qF 'firewall.@zone[$i].fullcone=1' "$UCID" || { echo "[sonic] uci-defaults missing zone gate" >&2; exit 1; }
grep -qF 'firewall.@defaults[0].flow_offloading=1' "$UCID" || { echo "[sonic] uci-defaults missing SFO" >&2; exit 1; }
grep -qF 'firewall.@defaults[0].flow_offloading_hw=1' "$UCID" || { echo "[sonic] uci-defaults missing HFO/WED" >&2; exit 1; }
# 精确匹配 uci delete 命令与 offload=0；不能用裸 'delete'（注释里也有）
# 也不能用裸 '=0'（脚本里的 i=0 会误伤）
if grep -qF 'uci -q delete' "$UCID" || grep -qE 'flow_offloading(_hw)?=.0' "$UCID"; then
    echo "[sonic] uci-defaults must not disable offloading" >&2; exit 1
fi

echo "[sonic] done: fullconenat replaced, sonic fullcone + SFO/HFO/WED defaults enabled"
