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
import sys
frag, target = sys.argv[1], sys.argv[2]

lines = [l.rstrip() for l in open(frag).read().splitlines() if l.strip()]
if not lines[0].startswith("\t"):
    lines[0] = "\t" + lines[0].lstrip()
    lines[1:] = ["\t\t" + l.lstrip() for l in lines[1:]]
block = "".join(l + "\n" for l in lines)
s = open(target).read()
if "fzs,5gcpe-p5)" not in s:
    start = s.index("mediatek_setup_interfaces()")
    pos = s.index("\tesac", start)
    s = s[:pos] + block + s[pos:]
open(target, "w").write(s)
PY
chmod +x "$NET"

echo "[p5] injected from $SRC : dts + filogic.mk + 02_network"



# =====================================================================
# 用 openwrt-sonic-fullcone 替换 ImmortalWrt 25.12 自带的 fullconenat
# 本文件之外不改仓库任何文件；以下动作都发生在云编译时的源码树/工作区。
# =====================================================================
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
CFG="$GITHUB_WORKSPACE/custom/0.config"
if [ -f "$CFG" ]; then
    sed -i 's/^CONFIG_PACKAGE_kmod-nft-fullcone=y/# CONFIG_PACKAGE_kmod-nft-fullcone is not set/' "$CFG"
fi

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

# ---- 3. 默认开启 sonic fullcone --------------------------------------
# sonic 的 fw4 要求：defaults.fullcone=1（全局总开关）+ 每个 masq zone
# 单独 option fullcone 1。ImmortalWrt 的 firewall.config 只有全局开关，补 zone。
python3 - <<'PY'
import pathlib, re
p = pathlib.Path("package/network/config/firewall/files/firewall.config")
s = p.read_text()
blocks = re.split(r"(?=^config )", s, flags=re.M)
for i, b in enumerate(blocks):
    if b.startswith("config defaults") and "option fullcone" not in b:
        blocks[i] = b.replace("config defaults\n",
                              "config defaults\n\toption fullcone\t\t1\n", 1)
    elif b.startswith("config zone") and re.search(r"option name\s+wan\b", b) and "option fullcone" not in b:
        blocks[i] = re.sub(r"(^\s*option\s+masq\s+1\s*$)",
                           lambda m: m.group(1) + "\n\toption fullcone\t\t1",
                           b, count=1, flags=re.M)
p.write_text("".join(blocks))
print("[sonic] firewall.config: zone-level fullcone added")
PY

# firewall4 的默认 /etc/config/firewall 来自它自己的 git 源码，diy 阶段
# 还不存在，用 uci-defaults 在首次启动时写入，最稳妥且幂等。
mkdir -p package/base-files/files/etc/uci-defaults
cat > package/base-files/files/etc/uci-defaults/99-sonic-fullcone <<'EOF'
#!/bin/sh
# Enable SONiC fullcone NAT by default (first boot only).
[ -f /etc/config/firewall ] || exit 0

uci -q set firewall.@defaults[0].fullcone='1'
uci -q set firewall.@defaults[0].flow_offloading='1'
uci -q set firewall.@defaults[0].flow_offloading_hw='1'

i=0
while uci -q get firewall.@zone[$i] >/dev/null 2>&1; do
    if [ "$(uci -q get firewall.@zone[$i].masq)" = "1" ]; then
        uci -q set firewall.@zone[$i].fullcone='1'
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
    package/network/config/firewall/patches/001-sonic-fullcone.patch \
    package/network/utils/nftables/patches/003-nftables-handle-fullcone-in-json-parser-and-optimizer.patch \
    package/base-files/files/etc/uci-defaults/99-sonic-fullcone ; do
    [ -f "$f" ] || { echo "[sonic] missing $f" >&2; exit 1; }
done
[ ! -e package/network/utils/fullconenat ] || { echo "[sonic] built-in fullconenat still present" >&2; exit 1; }

echo "[sonic] done: built-in fullconenat removed, sonic fullcone enabled by default"
