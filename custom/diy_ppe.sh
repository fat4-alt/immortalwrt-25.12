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
# USB/5G 模组 → 有线 / 无线 PPE 硬件加速：extdev 回送层（重写版，自包含）
#
# 背景：MTK PPE 的 FOE 表只认识 SoC 内部的 PSE 端口（GDM/WDMA/PPE/QDMA），
# USB 5G 模组的 netdev（wwan0 / usb0 / eth2 / rmnet*）不在其中。本层把
# 模组收到的「未过 NAT 的原始 skb」通过 QDMA TX 描述符以
# fport=PSE_PPE0_PORT 注入 PPE 查表引擎，命中 BIND 后由硬件改写并直接送到
# 有线 GDM / 无线 WDMA，CPU 不再参与——这才是 USB WAN 的真硬件加速。
# 上行（LAN/WiFi → 模组）没有 FOE 出口，仍走 CPU，属硬件拓扑限制。
#
# 实现包原先放在 custom/extdev/（仓库里已删除）。本版把 4 个文件全部
# 内嵌在本脚本里，diy 阶段直接生成到编译树，不再依赖任何外部文件：
#   1001-mtk-ppe-extdev.patch   → target/linux/mediatek/patches-6.12/
#   mtk_ppe_extdev.c/.h/_tx.c   → target/linux/mediatek/files-6.12/.../mediatek/
# 这两个目录分别是 OpenWrt 的「内核补丁」与「源码覆盖」标准机制。
#
# ★ 为什么这一版能正常开机（旧版会整机 watchdog 复位循环）：
#   extdev_init() 挂在 mtk_eth_offload_init()（PROBE 阶段），早于
#   register_netdev / mtk_tx_alloc / mtk_ppe_start。模组在 probe 期间就来包时，
#   写未启动的 PPE FOE 表 / 访问未分配的 TX ring 会 SError → 无限复位。
#   本版带 hw_ready 门闩：probe 只注册 notifier/hook（纯软件），只有 PPE
#   自有 GMAC 收到 NETDEV_UP（mtk_open 跑完 start_dma + ppe_start）才放行
#   learn / inject / GC；tx.c 另用 netif_running(dev) 做第二道保险。
#   叠加 stale 自愈（注入后硬件不消费就 retire 回软件路径）与运行时开关
#   /sys/module/mtk_eth/parameters/extdev_enable（echo 0 可免重刷回退）。
#
# ★ 与 sonic fullcone / WED / HFO 的关系：
#   - 补丁改 drivers/net/ethernet/mediatek/*，sonic 内核补丁改
#     net/netfilter/*，两者文件不相交、应用顺序前后不冲突。
#   - WED / flow_offloading / flow_offloading_hw 的默认值一律不碰
#     （filogic/config-6.12 本来就是 NET_MEDIATEK_SOC_WED=y，fw4 配置里
#     SFO/HFO 由上一节的 002 补丁写死为 1）。
#   - 只新增两个内核符号：CONFIG_NET_MEDIATEK_PPE_EXTDEV=y（本功能）与
#     CONFIG_NF_CONNTRACK=y（extdev.c 是 built-in，用 nf_ct_get 必须显式 y）。
#   - 无线 egress 默认仍走软件 flowtable：bind_hw() 直写 WDMA FOE 会跳过
#     __mtk_ppe_check_skb() 的 WED 侧学习，在 MT7981B 上会让 mt7915e
#     watchdog 复位 WiFi。USB→有线 LAN 是真 PPE，USB→WiFi 走软件路径，
#     主线「以太网 WAN→WiFi」的 WED offload 完全不受影响。
#     需要实验性 WDMA FOE 时：workflow env 设 EXTDEV_WIRELESS=1，或运行时
#     echo 1 > /sys/module/mtk_eth/parameters/extdev_wireless 逐级验证。
#
# 开关（workflow env 可覆盖，无需改文件）：
#   EXTDEV=0            完全不落地 extdev，纯回退（等价于本段不存在）
#   EXTDEV_WIRELESS=1   允许 USB/5G→WiFi 的 WDMA FOE（实验性，可能复位 WiFi）
#   EXTDEV_PREFIX=...   模组 WAN 口名前缀，逗号分隔，默认覆盖常见 5G 模组
# =====================================================================
EXTDEV="${EXTDEV:-1}"
EXTDEV_WIRELESS="${EXTDEV_WIRELESS:-0}"
EXTDEV_PREFIX="${EXTDEV_PREFIX:-wwan,usb,rmnet,eth2,eth3,eth4}"

if [ "$EXTDEV" != "1" ]; then
    echo "[extdev] disabled (EXTDEV=$EXTDEV) — no PPE extdev patch / sources"
else
    echo "[extdev] enable PPE backhaul: prefix=$EXTDEV_PREFIX wireless=$EXTDEV_WIRELESS"
    PDIR="target/linux/mediatek/patches-6.12"
    FDIR="target/linux/mediatek/files-6.12/drivers/net/ethernet/mediatek"
    KCFG="target/linux/mediatek/filogic/config-6.12"
    PATCH="$PDIR/1001-mtk-ppe-extdev.patch"

    if [ ! -d "$PDIR" ] || [ ! -f "$KCFG" ]; then
        # 内核小版本变了就不硬塞补丁，避免整次编译挂掉；其余功能照常。
        echo "[extdev] WARN: patches-6.12 / filogic config-6.12 不存在，跳过本段" >&2
    else
        mkdir -p "$PDIR" "$FDIR"

        cat > "$PATCH" <<'EXTDEV_PATCH_EOF'
From: USB/5G extdev PPE backport <local>
Subject: [PATCH] net: ethernet: mtk_eth_soc: external-device (USB/5G) PPE ingress

Downlink hardware offload for a USB 5G modem acting as WAN on Linux 6.12
mainline mtk_ppe (no mtk_hnat, no closed-source wifi). Packets are injected
into the PPE through a QDMA TX descriptor with fport=PSE_PPE0_PORT; FOE
entries are built with the mainline DSA/GDM/WDMA helpers and bound to their
hardware slot explicitly (6.12 leaves new entries UNBIND).

v2: does NOT modify mtk_tx_map() (its context differs after OpenWrt's own
patches). A per-CPU forward-port flag is read by mtk_tx_set_dma_desc_v2()
while mtk_start_xmit() runs synchronously. Only two hunks in mtk_eth_soc.c.

Generated by gen_patch.py against the real 6.12 source; verify with
`patch -p1 --dry-run` before building. Companion files mtk_ppe_extdev.{c,h}
and mtk_ppe_extdev_tx.c must be present in the same directory.

---
--- a/drivers/net/ethernet/mediatek/Kconfig
+++ b/drivers/net/ethernet/mediatek/Kconfig
@@ -25,6 +25,21 @@
 	  This driver supports the gigabit ethernet MACs in the
 	  MediaTek SoC family.
 
+config NET_MEDIATEK_PPE_EXTDEV
+	bool "PPE external-device (USB/5G modem) downlink offload"
+	depends on NET_MEDIATEK_SOC
+	depends on NET_MEDIATEK_SOC_WED
+	help
+	  Downlink-only PPE offload for a USB-attached 5G modem acting as WAN.
+	  Matched packets are re-injected into the PPE through a QDMA TX
+	  descriptor whose forward port is PSE_PPE0_PORT. FOE entries reuse the
+	  mainline DSA / GDM / WDMA egress encoders. Uplink stays on the CPU.
+	  WED is enabled by default on filogic (mt76 MODPARAMS); this option
+	  does not change any WED or flow-offload default. Conntrack is provided
+	  by firewall4 -> kmod-nft-offload -> kmod-nf-flow at build time, so it
+	  is intentionally NOT a Kconfig dependency (generic config has it off).
+	  Non-upstreamable.
+
 config NET_MEDIATEK_STAR_EMAC
 	tristate "MediaTek STAR Ethernet MAC support"
 	select PHYLIB
--- a/drivers/net/ethernet/mediatek/mtk_eth_soc.h
+++ b/drivers/net/ethernet/mediatek/mtk_eth_soc.h
@@ -1297,6 +1297,7 @@
 
 	struct mtk_ppe			*ppe[3];
 	struct rhashtable		flow_table;
+	struct mtk_extdev		*extdev;	/* NULL when extdev is off */
 
 	struct bpf_prog			__rcu *prog;
 
--- a/drivers/net/ethernet/mediatek/mtk_ppe.h
+++ b/drivers/net/ethernet/mediatek/mtk_ppe.h
@@ -398,6 +398,7 @@
 int mtk_foe_entry_set_queue(struct mtk_eth *eth, struct mtk_foe_entry *entry,
 			    unsigned int queue);
 int mtk_foe_entry_commit(struct mtk_ppe *ppe, struct mtk_flow_entry *entry);
+int mtk_foe_entry_bind_hw(struct mtk_ppe *ppe, struct mtk_flow_entry *entry);
 void mtk_foe_entry_clear(struct mtk_ppe *ppe, struct mtk_flow_entry *entry);
 int mtk_foe_entry_idle_time(struct mtk_ppe *ppe, struct mtk_flow_entry *entry);
 int mtk_ppe_debugfs_init(struct mtk_ppe *ppe, int index);
--- a/drivers/net/ethernet/mediatek/mtk_ppe.c
+++ b/drivers/net/ethernet/mediatek/mtk_ppe.c
@@ -694,6 +694,28 @@
 	return 0;
 }
 
+/* Explicitly bind a software FOE entry into its hardware slot.
+ * Mainline relies on the PPE sending the first packet to the CPU, where
+ * mtk_poll_rx() -> __mtk_ppe_check_skb() learns the slot number from the RX
+ * descriptor. An skb injected through PSE_PPE0_PORT cannot use that path
+ * (its sport is not a GDM, mtk_poll_rx() drops it), so compute the slot with
+ * the same mtk_ppe_hash_entry() the hardware uses and commit it now. */
+int mtk_foe_entry_bind_hw(struct mtk_ppe *ppe, struct mtk_flow_entry *entry)
+{
+	u32 hash;
+
+	if (!ppe || !entry)
+		return -EINVAL;
+
+	hash = mtk_ppe_hash_entry(ppe->eth, &entry->data);
+	spin_lock_bh(&ppe_lock);
+	entry->hash = (u16)hash;
+	__mtk_foe_entry_commit(ppe, &entry->data, hash);
+	spin_unlock_bh(&ppe_lock);
+
+	return (int)hash;
+}
+
 static void
 mtk_foe_entry_commit_subflow(struct mtk_ppe *ppe, struct mtk_flow_entry *entry,
 			     u16 hash)
@@ -940,9 +962,14 @@
 	return NULL;
 }
 
+extern void mtk_ppe_extdev_deinit(struct mtk_eth *eth);
+
 void mtk_ppe_deinit(struct mtk_eth *eth)
 {
 	int i;
+
+	if (IS_ENABLED(CONFIG_NET_MEDIATEK_PPE_EXTDEV))
+		mtk_ppe_extdev_deinit(eth);
 
 	for (i = 0; i < ARRAY_SIZE(eth->ppe); i++) {
 		if (!eth->ppe[i])
--- a/drivers/net/ethernet/mediatek/mtk_eth_soc.c
+++ b/drivers/net/ethernet/mediatek/mtk_eth_soc.c
@@ -1353,17 +1353,26 @@
 
 	WRITE_ONCE(desc->txd3, data);
 
-	 /* set forward port */
-	switch (mac->id) {
-	case MTK_GMAC1_ID:
-		data = PSE_GDM1_PORT << TX_DMA_FPORT_SHIFT_V2;
-		break;
-	case MTK_GMAC2_ID:
-		data = PSE_GDM2_PORT << TX_DMA_FPORT_SHIFT_V2;
-		break;
-	case MTK_GMAC3_ID:
-		data = PSE_GDM3_PORT << TX_DMA_FPORT_SHIFT_V2;
-		break;
+	/* set forward port. extdev injection overrides with PSE_PPE0_PORT. */
+	{
+		u8 mtk_extdev_get_fport(void); /* defined in mtk_ppe_extdev_tx.c */
+		u8 extdev_fport = mtk_extdev_get_fport();
+
+		if (extdev_fport) {
+			data = (u32)extdev_fport << TX_DMA_FPORT_SHIFT_V2;
+		} else {
+			switch (mac->id) {
+			case MTK_GMAC1_ID:
+				data = PSE_GDM1_PORT << TX_DMA_FPORT_SHIFT_V2;
+				break;
+			case MTK_GMAC2_ID:
+				data = PSE_GDM2_PORT << TX_DMA_FPORT_SHIFT_V2;
+				break;
+			case MTK_GMAC3_ID:
+				data = PSE_GDM3_PORT << TX_DMA_FPORT_SHIFT_V2;
+				break;
+			}
+		}
 	}
 
 	data |= TX_DMA_SWC_V2 | QID_BITS_V2(info->qid);
@@ -5491,3 +5500,8 @@
 MODULE_LICENSE("GPL");
 MODULE_AUTHOR("John Crispin <blogic@openwrt.org>");
 MODULE_DESCRIPTION("Ethernet driver for MediaTek SoC");
+
+/* Same translation unit: mtk_ppe_extdev_tx.c uses mtk_start_xmit(),
+ * mtk_cal_txd_req(), the TX ring and the per-CPU fport flag, all static
+ * above. It intentionally does NOT call mtk_tx_map() directly. */
+#include "mtk_ppe_extdev_tx.c"
--- a/drivers/net/ethernet/mediatek/mtk_ppe_offload.c
+++ b/drivers/net/ethernet/mediatek/mtk_ppe_offload.c
@@ -669,9 +669,22 @@
 	}
 }
 
+extern int mtk_ppe_extdev_init(struct mtk_eth *eth);
+
 int mtk_eth_offload_init(struct mtk_eth *eth, u8 id)
 {
+	int err;
+
 	if (!eth->ppe[id] || !eth->ppe[id]->foe_table)
 		return 0;
-	return rhashtable_init(&eth->flow_table, &mtk_flow_ht_params);
-}
+	err = rhashtable_init(&eth->flow_table, &mtk_flow_ht_params);
+	if (err)
+		return err;
+	if (id == 0 && IS_ENABLED(CONFIG_NET_MEDIATEK_PPE_EXTDEV))
+		mtk_ppe_extdev_init(eth);
+	return 0;
+}
+
+/* Same translation unit: mtk_ppe_extdev.c reuses the static
+ * mtk_flow_ht_params / mtk_flow_set_output_device() / WDMA helpers above. */
+#include "mtk_ppe_extdev.c"
EXTDEV_PATCH_EOF

        cat > "$FDIR/mtk_ppe_extdev.h" <<'EXTDEV_H_EOF'
/* SPDX-License-Identifier: GPL-2.0-only */
/*
 * External (USB/5G modem) ingress for the MAINLINE MediaTek PPE.
 *
 * Target: Linux 6.12 (ImmortalWrt / OpenWrt 25.12), mainline mt76 + mtk_ppe.
 * No closed-source mtwifi, no mediatek_hnat.
 *
 * Hardware model
 * --------------
 * The PPE FOE table only knows SoC-internal PSE ports (GDM1/2/3, WDMA0/1/2,
 * PPE0/1/2, QDMA TX/RX, DROP). A USB 5G modem netdev (wwan0/usb0/eth2) is
 * reached over xHCI -> CPU and is NOT one of them.
 *
 * BUT netsys exposes PSE_PPE0_PORT as a QDMA TX "forward port": a descriptor
 * with txd4[11:8] = PSE_PPE0_PORT hands the skb straight to the PPE lookup
 * engine instead of a physical GDM. The PPE then:
 *   - hashes ipv4.orig of the INJECTED (pre-NAT) packet,
 *   - on a BIND hit rewrites IP/port/L2/TTL/checksum from ipv4.new + l2,
 *   - pushes the packet to IB2.DEST_PORT (GDM / DSA / WDMA).
 * The CPU never sees the packet again. That is real hardware offload.
 *
 * We therefore:
 *   1) learn the downlink flow from the FIRST packet via a POST_ROUTING hook,
 *   2) build a normal HNAPT FOE entry using the very same helpers the mainline
 *      mtk_ppe_offload.c uses (mtk_foe_entry_prepare / set_ipv4_tuple /
 *      mtk_flow_set_output_device),
 *   3) on subsequent packets, intercept them at the USB netdev rx_handler
 *      (which runs at the very top of __netif_receive_skb, BEFORE ip_rcv and
 *      BEFORE any NAT), and inject the ORIGINAL, UNMODIFIED skb into PPE0.
 *
 * Uplink (LAN/WiFi -> USB modem) has no FOE egress port and stays on the CPU.
 * This is a hardware topology limit, not an implementation shortcut.
 */
#ifndef __MTK_PPE_EXTDEV_H
#define __MTK_PPE_EXTDEV_H

#include <linux/atomic.h>
#include <linux/if_ether.h>
#include <linux/netdevice.h>
#include <linux/rhashtable.h>
#include <linux/skbuff.h>
#include <linux/spinlock.h>
#include <linux/timer.h>
#include <linux/types.h>

struct mtk_eth;
struct mtk_flow_entry;
struct mtk_extdev;
struct dentry;

/* cookie space separation: mainline nft flowtable cookies come from nf_flowtable
 * and are small; keep our entries in a disjoint high range so the two never
 * collide inside eth->flow_table. */
#define MTK_EXTDEV_COOKIE_BASE		0x4000000000000000ULL
#define MTK_EXTDEV_COOKIE_MASK		0x3fffffffffffffffULL

#define MTK_EXTDEV_PREFIX_MAX		96
#define MTK_EXTDEV_FLOW_TIMEOUT		(30 * HZ)
#define MTK_EXTDEV_GC_INTERVAL		HZ
#define MTK_EXTDEV_STALE_LIMIT		8	/* inject rounds w/o HW hit -> retire */
#define MTK_EXTDEV_MAX_PORTS		8

/* Key is the 5-tuple of the packet AS IT ARRIVES on the USB modem (pre-NAT),
 * i.e. conntrack's REPLY tuple. Exactly the tuple stored in foe.ipv4.orig and
 * the tuple mtk_ppe_hash_entry() hashes in hardware. */
struct mtk_extdev_key {
	__be32	src_ip;
	__be32	dst_ip;
	__be16	src_port;
	__be16	dst_port;
	u8	l4proto;
	u8	pad[3];
};

struct mtk_extdev_flow {
	struct rhash_head	node;
	struct rcu_head		rcu;
	unsigned long		cookie;
	struct mtk_extdev_key	key;

	struct net_device	*odev;		/* egress net_device, ref held */
	s8			wed_index;
	u8			ppe_index;
	u16			foe_hash;

	struct mtk_flow_entry	*foe;		/* lives in eth->flow_table */

	unsigned long		last_used;
	u64			inject_pkts;
	u64			last_inject;	/* inject_pkts snapshot at last GC */
	u8			stale;		/* HW not consuming -> retire */
	u8			pending_remove;
};

struct mtk_extdev_port {
	struct list_head	list;
	struct rcu_head		rcu;
	struct net_device	*dev;
	struct mtk_extdev	*ed;	/* rx_handler_data 只存 port，需要自带上下文 */
	char			name[IFNAMSIZ];
};

struct mtk_extdev {
	struct mtk_eth		*eth;
	struct list_head	ports;
	struct rhashtable	flows;
	spinlock_t		lock;
	struct timer_list	gc;
	struct dentry		*dbg;
	struct notifier_block	nb;
	unsigned int		nr_ports;
	char			prefix[MTK_EXTDEV_PREFIX_MAX];

	/* Startup gate. mtk_ppe_extdev_init() runs from mtk_eth_offload_init()
	 * in the PROBE path (mtk_eth_soc.c:5121), which is BEFORE register_netdev
	 * (:5148), before mtk_tx_alloc() (only in ndo_open) and before
	 * mtk_ppe_start() (:3470). Touching FOE hardware / QDMA TX in that window
	 * panics the kernel on a watchdog reset loop. Only a NETDEV_UP on one of
	 * eth->netdev[] (which happens after mtk_open() -> mtk_start_dma() ->
	 * mtk_ppe_start() completed) is allowed to open the gate. */
	u8			hw_ready;

	/* counters, exported via debugfs */
	u64	rx_total;
	u64	rx_inject;
	u64	rx_pass;		/* first packets -> software path */
	u64	rx_drop;
	u64	learn_ok;
	u64	learn_fail;
	u64	aged_out;
	u64	stale_out;
	u64	tx_busy;
	u64	tx_fail;
	u64	wireless_skip;		/* WiFi egress left on software path */
};

/* ---- implemented in mtk_ppe_extdev_tx.c, included by mtk_eth_soc.c ------- */
int  mtk_ppe_extdev_inject(struct mtk_eth *eth, struct sk_buff *skb);

/* ---- implemented in mtk_ppe_extdev.c, included by mtk_ppe_offload.c ----- */
int  mtk_ppe_extdev_init(struct mtk_eth *eth);
void mtk_ppe_extdev_deinit(struct mtk_eth *eth);

extern const struct rhashtable_params mtk_extdev_flow_ht_params;

#endif /* __MTK_PPE_EXTDEV_H */
EXTDEV_H_EOF

        cat > "$FDIR/mtk_ppe_extdev.c" <<'EXTDEV_C_EOF'
/* SPDX-License-Identifier: GPL-2.0-only */
/*
 * External (USB/5G modem) ingress for the MAINLINE MediaTek PPE, Linux 6.12.
 *
 * This file is #included at the END of
 *   drivers/net/ethernet/mediatek/mtk_ppe_offload.c
 * so it can reuse the STATIC helpers of that translation unit:
 *   mtk_flow_ht_params, mtk_flow_set_output_device(), mtk_flow_get_dsa_port(),
 *   mtk_flow_get_wdma_info(), mtk_wed_flow_add()/remove().
 *
 * Flow of a downlink connection (LAN client -> internet, reply comes back on
 * the USB modem):
 *
 *   packet #1  wwan0 -> rx_handler (no entry) -> RX_HANDLER_PASS
 *              -> ip_rcv -> conntrack + SNAT -> POST_ROUTING hook
 *              -> build HNAPT FOE entry (orig = conntrack REPLY tuple,
 *                 new = post-NAT iphdr, egress = DSA / GDM only;
 *                 WDMA/WED egress is refused by default -- see below)
 *              -> mtk_foe_entry_commit()   (software hash bucket)
 *              -> mtk_foe_entry_bind_hw()  (write the actual hardware slot)
 *              -> register key in extdev rhashtable
 *
 *   packet #N  wwan0 -> rx_handler (entry found, hw BIND)
 *              -> mtk_ppe_extdev_inject() with fport = PSE_PPE0_PORT
 *              -> PPE hashes ipv4.orig, hits the BIND slot, rewrites
 *                 IP/port/L2/TTL/csum from ipv4.new + l2, pushes to
 *                 IB2.DEST_PORT (wired DSA/GDM or wireless WDMA).
 *              -> the skb is freed by the QDMA TX cleanup, CPU never sees it.
 *
 * This is genuine hardware offload; the only CPU work for packet #N is the
 * USB RX DMA + one descriptor write. Uplink stays on the CPU (no FOE egress
 * port exists for a USB device).
 */

#if IS_ENABLED(CONFIG_NET_MEDIATEK_PPE_EXTDEV)

#include <linux/debugfs.h>
#include <linux/etherdevice.h>
#include <linux/jhash.h>
#include <linux/ip.h>
#include <linux/moduleparam.h>
#include <linux/netdevice.h>
#include <linux/netfilter.h>
#include <linux/notifier.h>
#include <linux/netfilter_ipv4.h>
#include <linux/rtnetlink.h>
#include <linux/string.h>
#include <linux/tcp.h>
#include <linux/udp.h>
#include <net/dst.h>
#include <net/neighbour.h>
#include <net/netfilter/nf_conntrack.h>
#include <net/netfilter/nf_conntrack_tuple.h>
#include "mtk_ppe.h"
#include "mtk_wed.h"
#include "mtk_ppe_extdev.h"

/* Hardware-slot liveness check WITHOUT any external function symbol.
 *
 * v3 used mtk_foe_entry_get_mib() for stale detection, but in the
 * OpenWrt 25.12 / linux-6.12.118 build that symbol has no linkable
 * definition in the final vmlinux (it is not EXPORT_SYMBOL'd and the
 * stats path that references it is compiled out), so ld fails with
 * "undefined reference to mtk_foe_entry_get_mib".
 *
 * Instead read the FOE table entry directly. mtk_foe_get_entry() is a
 * static inline in mtk_eth_soc.h:1341 (ppe->foe_table + hash * foe_entry_size)
 * and MTK_FOE_IB1_STATE / MTK_FOE_STATE_BIND come from mtk_ppe.h. Both are
 * header-only -> zero linker dependencies.
 *
 * Semantics: PPE hardware refreshes/keeps a used slot in BIND state; a slot
 * that is never hit is aged out to INVALID by the PPE scan mode configured
 * in mtk_ppe_start(). If we keep injecting but the slot is no longer BIND,
 * the injected packets are NOT being consumed by hardware -> retire the flow
 * and fall back to the software path. */
static bool mtk_extdev_hw_slot_alive(struct mtk_ppe *ppe, u16 hash)
{
	struct mtk_foe_entry *hwe;

	if (!ppe || !ppe->foe_table || hash == 0xffff)
		return false;

	hwe = mtk_foe_get_entry(ppe, hash);
	if (!hwe)
		return false;

	return FIELD_GET(MTK_FOE_IB1_STATE, READ_ONCE(hwe->ib1)) ==
	       MTK_FOE_STATE_BIND;
}

static char *extdev_prefix = "wwan,usb,eth2";
module_param(extdev_prefix, charp, 0644);
MODULE_PARM_DESC(extdev_prefix,
	"comma-separated netdev name prefixes of USB/5G modem WAN interfaces");

/* Runtime kill switch. The module is built into mtk_eth, so the sysfs path is
 * /sys/module/mtk_eth/parameters/extdev_enable (NOT mtk_ppe_extdev). */
static bool extdev_enable = true;
module_param(extdev_enable, bool, 0644);
MODULE_PARM_DESC(extdev_enable,
	"set to 0 to fall back to software forwarding without reflashing");

/* === Wireless egress: OFF by default ==================================
 *
 * Symptom on MT7981B: with WED enabled, a FOE entry whose IB2.DEST_PORT is
 * PSE_WDMA0/1/2_PORT and which is bound straight into hardware by
 * mtk_foe_entry_bind_hw() makes the PPE push packets to a WDMA TX ring that
 * mt76/mtk_wed has not set up for this flow. Mainline avoids that by letting
 * the PPE send the first packet back to the CPU, where
 * __mtk_ppe_check_skb() completes the WED-side learning; bind_hw() skips
 * that step. Result: WED/WDMA hang -> mt7915e firmware watchdog -> WiFi
 * resets in a loop.
 *
 * Therefore this layer NEVER builds a WDMA FOE entry unless explicitly
 * allowed. USB/5G -> WiFi then stays on the software flowtable (still fast,
 * still correct), while USB/5G -> wired LAN keeps genuine PPE offload.
 * Mainline's own Ethernet-WAN -> WiFi WED offload is untouched.
 *
 * Runtime: echo 1 > /sys/module/mtk_eth/parameters/extdev_wireless
 * (NOT recommended until verified on your exact SoC/firmware). */
static bool extdev_wireless;
module_param(extdev_wireless, bool, 0644);
MODULE_PARM_DESC(extdev_wireless,
	"allow USB/5G -> WiFi WDMA FOE entries (default 0, may reset WiFi)");

const struct rhashtable_params mtk_extdev_flow_ht_params = {
	.head_offset		= offsetof(struct mtk_extdev_flow, node),
	.key_offset		= offsetof(struct mtk_extdev_flow, cookie),
	.key_len		= sizeof(unsigned long),
	.automatic_shrinking	= true,
};

/* ------------------------------------------------------------------ */
/* tuple key: MUST match the bytes of the packet as it arrives on USB   */
/* ------------------------------------------------------------------ */

static inline unsigned long
mtk_extdev_key_cookie(__be32 src_ip, __be32 dst_ip,
		      __be16 src_port, __be16 dst_port, u8 l4proto)
{
	u32 h = jhash_3words((__force u32)src_ip ^ (__force u32)dst_ip,
			     ((__force u32)src_port << 16) | (__force u32)dst_port,
			     l4proto, 0x9e3779b9UL);
	return MTK_EXTDEV_COOKIE_BASE | (h & MTK_EXTDEV_COOKIE_MASK);
}

static inline bool
mtk_extdev_skb_key(struct sk_buff *skb, struct mtk_extdev_key *k)
{
	struct iphdr *iph;
	__be16 *ports;

	if (skb->protocol != htons(ETH_P_IP))
		return false;
	if (!pskb_may_pull(skb, sizeof(struct iphdr) + 4))
		return false;

	iph = ip_hdr(skb);
	if (iph->version != 4 || iph->ihl < 5)
		return false;
	/* IP_MF (0x2000) | IP_OFFSET (0x1FFF) == 0x3FFF. Those macros live in
	 * <net/ip.h>, which pulls in a lot of conntrack/ipstack internals;
	 * use the numeric value so this file stays header-light. */
	if (iph->frag_off & htons(0x3fff))
		return false;
	if (iph->protocol != IPPROTO_TCP && iph->protocol != IPPROTO_UDP)
		return false;
	if (skb_is_gso(skb))
		return false;
	if (skb_vlan_tag_present(skb))
		return false;

	ports = (__be16 *)((u8 *)iph + iph->ihl * 4);
	k->src_ip   = iph->saddr;
	k->dst_ip   = iph->daddr;
	k->src_port = ports[0];
	k->dst_port = ports[1];
	k->l4proto  = iph->protocol;
	memset(k->pad, 0, sizeof(k->pad));
	return true;
}

static bool mtk_extdev_name_matches(struct mtk_extdev *ed, const char *name)
{
	char buf[MTK_EXTDEV_PREFIX_MAX];
	char *p = buf, *tok;

	strscpy(buf, ed->prefix, sizeof(buf));
	while ((tok = strsep(&p, ",")) != NULL) {
		if (*tok && !strncmp(name, tok, strlen(tok)))
			return true;
	}
	return false;
}

/* Never hijack a netdev the PPE already owns, nor a bridge slave that has
 * its own rx_handler. A USB WAN is a plain L3 interface here. */
static bool mtk_extdev_is_candidate(struct mtk_extdev *ed,
				    struct net_device *dev)
{
	int i;

	if (!mtk_extdev_name_matches(ed, dev->name))
		return false;
	for (i = 0; i < MTK_MAX_DEVS; i++)
		if (ed->eth->netdev[i] == dev)
			return false;
	if (netdev_uses_dsa(dev))
		return false;
	/* A bridge slave already owns rx_handler; netdev_rx_handler_register()
	 * will return -EBUSY and we log a clear hint. No need for if_bridge.h
	 * helpers here (their availability varies across 6.12.y releases). */
	return true;
}

/* ------------------------------------------------------------------ */
/* flow lifecycle                                                      */
/* ------------------------------------------------------------------ */

static void mtk_extdev_flow_free(struct mtk_extdev *ed,
				 struct mtk_extdev_flow *f)
{
	struct mtk_eth *eth = ed->eth;

	if (f->foe) {
		mtk_foe_entry_clear(eth->ppe[f->ppe_index], f->foe);
		rhashtable_remove_fast(&eth->flow_table, &f->foe->node,
				       mtk_flow_ht_params);
		if (f->wed_index >= 0)
			mtk_wed_flow_remove(f->wed_index);
		kfree(f->foe);
		f->foe = NULL;
	}
	dev_put(f->odev);
	kfree_rcu(f, rcu);
}

static void mtk_extdev_flow_del(struct mtk_extdev *ed, unsigned long cookie)
{
	struct mtk_extdev_flow *f;

	f = rhashtable_lookup_fast(&ed->flows, &cookie,
				   mtk_extdev_flow_ht_params);
	if (!f)
		return;
	if (rhashtable_remove_fast(&ed->flows, &f->node,
				   mtk_extdev_flow_ht_params) == 0)
		mtk_extdev_flow_free(ed, f);
}

/* ------------------------------------------------------------------ */
/* Build the FOE entry. Uses the exact same primitives as the mainline  */
/* mtk_flow_offload_replace(), so DSA / WDMA / PSE encoding is correct. */
/* ------------------------------------------------------------------ */

static int mtk_extdev_learn(struct mtk_extdev *ed, struct sk_buff *skb,
			    struct nf_conn *ct,
			    const struct nf_hook_state *state)
{
	struct mtk_eth *eth = ed->eth;
	const struct nf_conntrack_tuple *rt;
	struct mtk_extdev_key key = {};
	struct mtk_extdev_flow *f;
	struct mtk_flow_entry *entry;
	struct mtk_foe_entry foe;
	struct iphdr *iph;
	struct neighbour *neigh;
	struct net_device *odev;
	unsigned long cookie;
	__be16 *l4;
	u8 src_mac[ETH_ALEN], dst_mac[ETH_ALEN];
	int wed_index = -1, ppe_index = 0, slot = -1, err;

	/* Startup gate: do not touch FOE hardware before mtk_ppe_start() has run.
	 * learn() is reached from a POST_ROUTING hook that is registered during
	 * probe; a 5G modem can already be pushing traffic at that point. Writing
	 * a BIND entry into a PPE that has not been started is a reliable way to
	 * panic the box into a watchdog reset loop. */
	if (unlikely(!READ_ONCE(ed->hw_ready)))
		return -EOPNOTSUPP;

	/* Only IPv4 TCP/UDP for now. Everything else stays on the CPU. */
	if (!mtk_extdev_skb_key(skb, &key))
		return -EOPNOTSUPP;

	/* The POST_ROUTING skb is already NAT-ed. We need the PRE-NAT tuple
	 * (what the NEXT packet will look like on wwan0) from conntrack's
	 * REPLY direction, and the POST-NAT values from the current iphdr. */
	rt = &ct->tuplehash[IP_CT_DIR_REPLY].tuple;
	if (rt->src.l3num != AF_INET)
		return -EOPNOTSUPP;

	iph = ip_hdr(skb);
	l4 = (__be16 *)((u8 *)iph + iph->ihl * 4);

	cookie = mtk_extdev_key_cookie(rt->src.u3.ip, rt->dst.u3.ip,
				      rt->src.u.all, rt->dst.u.all,
				      key.l4proto);
	if (rhashtable_lookup_fast(&ed->flows, &cookie,
				   mtk_extdev_flow_ht_params))
		return -EEXIST;

	odev = skb_dst(skb) ? skb_dst(skb)->dev : state->out;
	if (!odev)
		return -ENODEV;

	/* L2 header the PPE will write on the egress side.
	 * mtk_flow_set_output_device() below is the single authority on egress
	 * validation: it returns -EOPNOTSUPP for anything that is not a WDMA
	 * path, a MTK DSA user port, or one of eth->netdev[0..2]. Do not
	 * pre-validate here (dev_fill_forward_path needs a real daddr). */
	if (!skb_dst(skb))
		return -ENODEV;
	neigh = dst_neigh_lookup(skb_dst(skb), &iph->daddr);
	if (!neigh || is_zero_ether_addr(neigh->ha)) {
		if (neigh)
			neigh_release(neigh);
		return -ENOENT;
	}
	ether_addr_copy(dst_mac, neigh->ha);
	neigh_release(neigh);
	ether_addr_copy(src_mac, odev->dev_addr);
	if (!is_valid_ether_addr(src_mac) || !is_valid_ether_addr(dst_mac))
		return -EINVAL;

	/* ---- FOE: orig = injected (pre-NAT) packet, new = post-NAT ------- */
	err = mtk_foe_entry_prepare(eth, &foe, MTK_PPE_PKT_TYPE_IPV4_HNAPT,
				    key.l4proto, 0, src_mac, dst_mac);
	if (err)
		return err;

	err = mtk_foe_entry_set_ipv4_tuple(eth, &foe, false,
					   rt->src.u3.ip, rt->src.u.all,
					   rt->dst.u3.ip, rt->dst.u.all);
	if (err)
		return err;
	err = mtk_foe_entry_set_ipv4_tuple(eth, &foe, true,
					   iph->saddr, l4[0],
					   iph->daddr, l4[1]);
	if (err)
		return err;

	/* Handles WDMA (wireless WED), DSA user ports and plain GDM,
	 * including queue selection. This is the mainline helper. It only fills
	 * `foe` -- it has no external side effects, so bailing out below is
	 * safe (no mtk_wed_flow_add() has run yet). */
	err = mtk_flow_set_output_device(eth, &foe, odev, dst_mac, &wed_index);
	if (err)
		return err;

	/* *** Do NOT offload wireless egress from this layer ***
	 * A WDMA-bound FOE written straight into hardware by bind_hw() skips
	 * the WED-side learning that __mtk_ppe_check_skb() would do, and makes
	 * the PPE push to a WDMA ring mt76 has not prepared. That resets WiFi.
	 * Leave USB/5G -> WiFi on the software path; wired egress still gets
	 * real PPE offload. */
	if (wed_index >= 0 && !extdev_wireless) {
		ed->wireless_skip++;
		return -EOPNOTSUPP;
	}

	if (wed_index >= 0) {
		err = mtk_wed_flow_add(wed_index);
		if (err < 0)
			return err;
	}

	entry = kzalloc(sizeof(*entry), GFP_ATOMIC);
	if (!entry) {
		err = -ENOMEM;
		goto err_wed;
	}
	entry->cookie    = cookie;
	entry->type      = MTK_FLOW_TYPE_L4;
	entry->ppe_index = ppe_index;
	entry->wed_index = wed_index;
	memcpy(&entry->data, &foe, sizeof(entry->data));

	/* Software bookkeeping (shared with the mainline driver so that
	 * __mtk_ppe_check_skb(), ageing and stats see this entry). */
	err = mtk_foe_entry_commit(eth->ppe[ppe_index], entry);
	if (err < 0)
		goto err_entry;
	err = rhashtable_insert_fast(&eth->flow_table, &entry->node,
				     mtk_flow_ht_params);
	if (err < 0)
		goto err_clear;

	/* *** The 6.12-specific step ***
	 * mtk_foe_entry_commit() only links the entry into the software hash
	 * bucket and leaves entry->hash == 0xffff (UNBIND). Normally the PPE
	 * would send the first packet to the CPU and mtk_poll_rx() ->
	 * __mtk_ppe_check_skb() would write the hardware slot. A packet we
	 * inject through PSE_PPE0_PORT that misses would come back on a sport
	 * that mtk_poll_rx() refuses (only GDM1/2/3 map to a mac), so that
	 * learning path cannot complete. Bind the slot ourselves instead. */
	slot = mtk_foe_entry_bind_hw(eth->ppe[ppe_index], entry);
	if (slot < 0) {
		err = slot;
		goto err_unlink;
	}

	f = kzalloc(sizeof(*f), GFP_ATOMIC);
	if (!f) {
		err = -ENOMEM;
		goto err_unlink;
	}
	f->cookie	= cookie;
	f->key		= key;
	f->odev		= odev;
	f->wed_index	= wed_index;
	f->ppe_index	= ppe_index;
	f->foe		= entry;
	f->foe_hash	= (u16)slot;
	f->last_used	= jiffies;

	err = rhashtable_insert_fast(&ed->flows, &f->node,
				     mtk_extdev_flow_ht_params);
	if (err < 0) {
		kfree(f);
		goto err_unlink;
	}
	dev_hold(odev);

	ed->learn_ok++;
	return 0;

err_unlink:
	rhashtable_remove_fast(&eth->flow_table, &entry->node,
			       mtk_flow_ht_params);
err_clear:
	mtk_foe_entry_clear(eth->ppe[ppe_index], entry);
err_entry:
	kfree(entry);
err_wed:
	if (wed_index >= 0)
		mtk_wed_flow_remove(wed_index);
	ed->learn_fail++;
	return err;
}

/* ------------------------------------------------------------------ */
/* rx_handler: runs at the TOP of __netif_receive_skb, before ip_rcv   */
/* and before any NAT. The skb here is byte-identical to packet #N on   */
/* the wire, which is exactly what foe.ipv4.orig was built from.        */
/* ------------------------------------------------------------------ */

static rx_handler_result_t
mtk_extdev_rx_handler(struct sk_buff **pskb)
{
	struct sk_buff *skb = *pskb;
	struct mtk_extdev_port *p;
	struct mtk_extdev *ed;
	struct mtk_extdev_flow *f;
	struct mtk_extdev_key key;
	unsigned long cookie;
	int ret;

	p = rcu_dereference(skb->dev->rx_handler_data);
	if (unlikely(!p || !p->ed))
		return RX_HANDLER_PASS;
	ed = p->ed;
	ed->rx_total++;

	/* Before the GMAC netdev comes UP, mtk_ppe_start() has not run and the
	 * QDMA TX ring is not allocated. Never inject in that window. */
	if (unlikely(!READ_ONCE(ed->hw_ready)))
		goto pass;

	if (unlikely(!extdev_enable))
		goto pass;

	if (!mtk_extdev_skb_key(skb, &key))
		goto pass;

	cookie = mtk_extdev_key_cookie(key.src_ip, key.dst_ip,
				       key.src_port, key.dst_port,
				       key.l4proto);

	rcu_read_lock();
	f = rhashtable_lookup_fast(&ed->flows, &cookie,
				   mtk_extdev_flow_ht_params);
	if (!f || !f->foe || f->stale) {
		rcu_read_unlock();
		goto pass;		/* first packet, or flow retired */
	}
	if (unlikely(f->foe->hash == 0xffff)) {
		rcu_read_unlock();
		goto pass;		/* hardware slot not bound (race) */
	}

	f->last_used = jiffies;
	f->inject_pkts++;

	ret = mtk_ppe_extdev_inject(ed->eth, skb);
	rcu_read_unlock();

	if (ret == 0) {
		ed->rx_inject++;
		/* skb is now owned by the QDMA TX ring. Returning CONSUMED is
		 * mandatory: it must NOT continue up the receive path. */
		return RX_HANDLER_CONSUMED;
	}

	if (ret == -EAGAIN)
		ed->tx_busy++;
	else
		ed->tx_fail++;

	/* Ring full / reset / GSO: let this one packet through the software
	 * stack. Connection survives, next packet will try injection again. */
pass:
	ed->rx_pass++;
	return RX_HANDLER_PASS;
}

/* ------------------------------------------------------------------ */
/* netfilter hook: learn on the first post-NAT packet                   */
/* ------------------------------------------------------------------ */

static unsigned int
mtk_extdev_postrouting(void *priv, struct sk_buff *skb,
		       const struct nf_hook_state *state)
{
	struct mtk_extdev *ed = priv;
	struct mtk_extdev_port *p;
	struct nf_conn *ct;
	enum ip_conntrack_info ctinfo;
	struct net_device *idev;
	bool ours = false;

	idev = skb->dev ? skb->dev : state->in;
	if (!idev)
		return NF_ACCEPT;

	rcu_read_lock();
	list_for_each_entry_rcu(p, &ed->ports, list) {
		if (p->dev == idev) {
			ours = true;
			break;
		}
	}
	rcu_read_unlock();
	if (!ours)
		return NF_ACCEPT;

	ct = nf_ct_get(skb, &ctinfo);
	if (!ct)
		return NF_ACCEPT;

	mtk_extdev_learn(ed, skb, ct, state);
	return NF_ACCEPT;		/* never drop on a learning failure */
}

static const struct nf_hook_ops mtk_extdev_nf_ops[] = {
	{
		.hook	 = mtk_extdev_postrouting,
		.pf	 = NFPROTO_IPV4,
		.hooknum = NF_INET_POST_ROUTING,
		.priority = NF_IP_PRI_LAST - 1,
	},
};

/* ------------------------------------------------------------------ */
/* Ageing + stale detection.
 *
 * If the QDMA/PSE forward-port trick does not make the PPE consume our
 * packets on a given SoC (netsys version differences), a naive implementation
 * black-holes the connection: "ping works, TCP/UDP dead" (a well-known
 * symptom with external-device HNAT). Guard against it: read the FOE slot's
 * IB1 state directly (header-only inline, no external symbol). If we keep
 * injecting but the slot is no longer BIND, hardware is not consuming our
 * packets -> retire the flow and fall back to software. Never silently lose
 * traffic.
 * ------------------------------------------------------------------ */

static void mtk_extdev_gc(struct timer_list *t)
{
	struct mtk_extdev *ed = from_timer(ed, t, gc);
	struct mtk_extdev_flow *f;
	struct rhashtable_iter it;
	unsigned long doomed[64];
	int i, ndoomed = 0;

	/* Startup gate. The GC reads hardware FOE table memory every second;
	 * doing that before mtk_ppe_start() is unsafe. Just re-arm the timer. */
	if (unlikely(!READ_ONCE(ed->hw_ready))) {
		mod_timer(&ed->gc, jiffies + MTK_EXTDEV_GC_INTERVAL);
		return;
	}

	/* rhashtable_walk_start() returns VOID in 6.12 (it used to return int
	 * in older kernels). Do not test its return value. */
	rhashtable_walk_enter(&ed->flows, &it);
	rhashtable_walk_start(&it);

	/* Two-phase: never remove entries while the walker is active -- the
	 * rhashtable documentation forbids it (may skip / revisit objects).
	 * Collect cookies, then delete after walk_stop(). */
	while ((f = rhashtable_walk_next(&it)) != NULL) {
		u64 prev_inj;
		bool alive, retire = false;

		if (IS_ERR(f))
			continue;

		prev_inj = f->last_inject;
		f->last_inject = f->inject_pkts;

		alive = mtk_extdev_hw_slot_alive(ed->eth->ppe[f->ppe_index],
						 f->foe_hash);
		if (alive) {
			/* Slot still BIND: hardware owns this flow. */
			f->stale = 0;
		} else if (prev_inj && f->inject_pkts > prev_inj) {
			/* We are injecting, but the hardware slot is gone. */
			if (++f->stale >= MTK_EXTDEV_STALE_LIMIT) {
				netdev_warn(f->odev,
					"extdev: PPE slot %u not BIND while injecting, "
					"retiring flow (software fallback)\n",
					f->foe_hash);
				ed->stale_out++;
				retire = true;
			}
		}

		if (!retire &&
		    time_after(jiffies, f->last_used + MTK_EXTDEV_FLOW_TIMEOUT)) {
			ed->aged_out++;
			retire = true;
		}

		if (retire && ndoomed < ARRAY_SIZE(doomed))
			doomed[ndoomed++] = f->cookie;
	}
	rhashtable_walk_stop(&it);
	rhashtable_walk_exit(&it);

	for (i = 0; i < ndoomed; i++)
		mtk_extdev_flow_del(ed, doomed[i]);

	mod_timer(&ed->gc, jiffies + MTK_EXTDEV_GC_INTERVAL);
}

/* ------------------------------------------------------------------ */
/* Bind / unbind USB netdevs, including hotplug                        */
/* ------------------------------------------------------------------ */

/* @have_rtnl: caller already holds rtnl_mutex (netdev notifier callbacks and
 * the initial for_each_netdev() sweep do). netdev_rx_handler_register()
 * requires it, and taking it twice would deadlock. */
static int mtk_extdev_bind(struct mtk_extdev *ed, struct net_device *dev,
			   bool have_rtnl)
{
	struct mtk_extdev_port *p;
	int err;

	if (!mtk_extdev_is_candidate(ed, dev))
		return 0;

	/* Called under rtnl_mutex (notifier / init sweep), so a plain
	 * list_for_each_entry is sufficient and avoids a lockdep RCU warning. */
	list_for_each_entry(p, &ed->ports, list)
		if (p->dev == dev)
			return 0;

	if (ed->nr_ports >= MTK_EXTDEV_MAX_PORTS)
		return -ENOSPC;

	p = kzalloc(sizeof(*p), GFP_KERNEL);
	if (!p)
		return -ENOMEM;
	p->dev = dev;
	p->ed = ed;		/* rx_handler_data = p; rx_handler needs ed back */
	strscpy(p->name, dev->name, sizeof(p->name));
	dev_hold(dev);

	if (!have_rtnl)
		rtnl_lock();
	err = netdev_rx_handler_register(dev, mtk_extdev_rx_handler, p);
	if (err) {
		if (!have_rtnl)
			rtnl_unlock();
		if (err == -EBUSY)
			netdev_warn(dev, "extdev: rx_handler busy (bridged?); "
				    "keep the 5G WAN unbridged for PPE injection\n");
		goto err_put;
	}
	list_add_tail_rcu(&p->list, &ed->ports);
	ed->nr_ports++;
	if (!have_rtnl)
		rtnl_unlock();

	netdev_info(dev, "extdev: bound, injecting matched flows into PSE_PPE0_PORT\n");
	return 0;

err_put:
	dev_put(dev);
	kfree(p);
	return err;
}

/* Is this one of the GMAC netdevs owned by mtk_eth_soc itself? A NETDEV_UP on
 * such a device is the only reliable signal that mtk_open() has finished:
 *   mtk_open() -> mtk_start_dma() -> mtk_dma_init() -> mtk_tx_alloc()
 *              -> mtk_ppe_start()  (PPE hardware now live)
 *   then the netdev core emits NETDEV_UP.
 * That is the point where it becomes safe to write FOE entries / submit QDMA
 * TX descriptors. Before that, the PPE is not started and the TX ring is not
 * allocated; touching either panics the box into a watchdog reset loop. */
static bool mtk_extdev_is_ppe_netdev(struct mtk_extdev *ed,
				     struct net_device *dev)
{
	int i;

	for (i = 0; i < MTK_MAX_DEVS; i++)
		if (ed->eth->netdev[i] == dev)
			return true;
	return false;
}

static int mtk_extdev_netdev_event(struct notifier_block *nb,
				   unsigned long event, void *ptr)
{
	struct net_device *dev = netdev_notifier_info_to_dev(ptr);
	struct mtk_extdev *ed = container_of(nb, struct mtk_extdev, nb);

	if (mtk_extdev_is_ppe_netdev(ed, dev)) {
		if (event == NETDEV_UP) {
			WRITE_ONCE(ed->hw_ready, 1);
			/* Arm the GC now that the PPE is started; mod_timer() is
			 * idempotent, so repeated UP events are harmless. */
			mod_timer(&ed->gc, jiffies + MTK_EXTDEV_GC_INTERVAL);
			netdev_info(dev, "extdev: PPE/DMA ready, injection enabled\n");
		} else if (event == NETDEV_DOWN || event == NETDEV_GOING_DOWN) {
			WRITE_ONCE(ed->hw_ready, 0);
		}
	}

	if (event == NETDEV_REGISTER || event == NETDEV_UP)
		mtk_extdev_bind(ed, dev, true);
	else if (event == NETDEV_UNREGISTER) {
		struct mtk_extdev_port *p, *n;
		list_for_each_entry_safe(p, n, &ed->ports, list) {
			if (p->dev != dev)
				continue;
			list_del_rcu(&p->list);
			ed->nr_ports--;
			netdev_rx_handler_unregister(p->dev);
			dev_put(p->dev);
			kfree_rcu(p, rcu);
		}
	}
	return NOTIFY_DONE;
}

/* ------------------------------------------------------------------ */
/* init / deinit                                                        */
/* ------------------------------------------------------------------ */

int mtk_ppe_extdev_init(struct mtk_eth *eth)
{
	struct mtk_extdev *ed;
	struct net_device *dev;
	int err, i;

	if (!eth->ppe[0] || !eth->ppe[0]->foe_table)
		return 0;		/* no PPE on this SoC */

	/* Only mtk_tx_set_dma_desc_v2() (netsys v2/v3) honours the forward-port
	 * override. On v1 the descriptor has a different layout and an injected
	 * skb would leave through a real GDM port. Refuse to start instead. */
	if (!mtk_is_netsys_v2_or_greater(eth)) {
		pr_warn("mtk_ppe_extdev: netsys v1 not supported, disabled\n");
		return 0;
	}

	ed = kzalloc(sizeof(*ed), GFP_KERNEL);
	if (!ed)
		return -ENOMEM;
	ed->eth = eth;
	/* kzalloc already zeroed it; be explicit: init runs in the PROBE path,
	 * long before any GMAC netdev is UP. All hardware access stays gated
	 * until mtk_extdev_netdev_event() sees NETDEV_UP on eth->netdev[]. */
	WRITE_ONCE(ed->hw_ready, 0);
	INIT_LIST_HEAD(&ed->ports);
	spin_lock_init(&ed->lock);
	strscpy(ed->prefix, extdev_prefix, sizeof(ed->prefix));
	ed->nb.notifier_call = mtk_extdev_netdev_event;

	err = rhashtable_init(&ed->flows, &mtk_extdev_flow_ht_params);
	if (err)
		goto err_free;
	err = register_netdevice_notifier(&ed->nb);
	if (err)
		goto err_ht;
	err = nf_register_net_hooks(&init_net, mtk_extdev_nf_ops,
				    ARRAY_SIZE(mtk_extdev_nf_ops));
	if (err)
		goto err_notifier;

	/* Deliberately NOT mod_timer() here. The GC touches FOE hardware memory;
	 * it is armed by mtk_extdev_netdev_event() on the first NETDEV_UP of a
	 * PPE-owned GMAC, i.e. after mtk_ppe_start(). timer_setup() alone is
	 * harmless (no callback runs), and deinit's del_timer_sync() is safe. */
	timer_setup(&ed->gc, mtk_extdev_gc, 0);

	ed->dbg = debugfs_create_dir("mtk_ppe_extdev", NULL);
	debugfs_create_u64("rx_total",  0444, ed->dbg, &ed->rx_total);
	debugfs_create_u64("rx_inject", 0444, ed->dbg, &ed->rx_inject);
	debugfs_create_u64("rx_pass",   0444, ed->dbg, &ed->rx_pass);
	debugfs_create_u64("learn_ok",  0444, ed->dbg, &ed->learn_ok);
	debugfs_create_u64("learn_fail",0444, ed->dbg, &ed->learn_fail);
	debugfs_create_u64("aged_out",  0444, ed->dbg, &ed->aged_out);
	debugfs_create_u64("stale_out", 0444, ed->dbg, &ed->stale_out);
	debugfs_create_u64("tx_busy",   0444, ed->dbg, &ed->tx_busy);
	debugfs_create_u64("tx_fail",   0444, ed->dbg, &ed->tx_fail);
	debugfs_create_u64("wireless_skip", 0444, ed->dbg, &ed->wireless_skip);
	debugfs_create_u8("hw_ready", 0444, ed->dbg, &ed->hw_ready);

	eth->extdev = ed;

	/* Devices that already exist (modem probed before mtk_eth_soc). */
	rtnl_lock();
	for_each_netdev(&init_net, dev)
		mtk_extdev_bind(ed, dev, true);

	/* Edge case: a GMAC may already be UP before this notifier is registered
	 * (no further NETDEV_UP would arrive). Only open the gate when the
	 * netdev is genuinely running -- at that point mtk_open() has already
	 * completed mtk_start_dma() + mtk_ppe_start(), so hardware is live. */
	for (i = 0; i < MTK_MAX_DEVS; i++) {
		struct net_device *gdev = eth->netdev[i];

		if (gdev && netif_running(gdev)) {
			WRITE_ONCE(ed->hw_ready, 1);
			mod_timer(&ed->gc, jiffies + MTK_EXTDEV_GC_INTERVAL);
			break;
		}
	}
	rtnl_unlock();

	pr_info("mtk_ppe_extdev: registered (probe), hw_ready=%d, "
		"PSE_PPE0_PORT injection gated until GMAC NETDEV_UP "
		"(prefix=%s, WED_compiled=%d, wireless_egress=%d)\n",
		READ_ONCE(ed->hw_ready), ed->prefix,
		IS_ENABLED(CONFIG_NET_MEDIATEK_SOC_WED), extdev_wireless);
	return 0;

err_notifier:
	unregister_netdevice_notifier(&ed->nb);
err_ht:
	rhashtable_destroy(&ed->flows);
err_free:
	kfree(ed);
	return err;
}

void mtk_ppe_extdev_deinit(struct mtk_eth *eth)
{
	struct mtk_extdev *ed = eth->extdev;
	struct mtk_extdev_port *p, *n;
	struct rhashtable_iter it;
	struct mtk_extdev_flow *f;

	if (!ed)
		return;
	eth->extdev = NULL;
	WRITE_ONCE(ed->hw_ready, 0);

	del_timer_sync(&ed->gc);
	unregister_netdevice_notifier(&ed->nb);
	nf_unregister_net_hooks(&init_net, mtk_extdev_nf_ops,
				ARRAY_SIZE(mtk_extdev_nf_ops));
	debugfs_remove_recursive(ed->dbg);

	rhashtable_walk_enter(&ed->flows, &it);
	rhashtable_walk_start(&it);
	/* Only free the objects here. Removing from ed->flows while walking is
	 * forbidden; rhashtable_destroy() below discards the whole table. */
	while ((f = rhashtable_walk_next(&it)) != NULL) {
		if (!IS_ERR(f))
			mtk_extdev_flow_free(ed, f);
	}
	rhashtable_walk_stop(&it);
	rhashtable_walk_exit(&it);
	rhashtable_destroy(&ed->flows);

	rtnl_lock();
	list_for_each_entry_safe(p, n, &ed->ports, list) {
		list_del_rcu(&p->list);
		ed->nr_ports--;
		netdev_rx_handler_unregister(p->dev);
		dev_put(p->dev);
		kfree_rcu(p, rcu);
	}
	rtnl_unlock();
	kfree(ed);
}

#endif /* CONFIG_NET_MEDIATEK_PPE_EXTDEV */
EXTDEV_C_EOF

        cat > "$FDIR/mtk_ppe_extdev_tx.c" <<'EXTDEV_TX_EOF'
/* SPDX-License-Identifier: GPL-2.0-only */
/*
 * CPU -> PPE0 injection over the QDMA TX ring.
 *
 * This file is #included at the END of drivers/net/ethernet/mediatek/mtk_eth_soc.c
 * so it can see that translation unit's static helpers and the TX ring.
 *
 * >>> IMPORTANT: 6.12 portability note <<<
 * OpenWrt 25.12 ships linux-6.12.118 with a stack of its own patches
 * (750/751 mtk_eth_soc mt7987 support, hack-6.12/730 hw dump, ...). In that
 * tree mtk_tx_map() has a DIFFERENT context/signature than vanilla v6.12, so
 * an earlier patch that modified mtk_tx_map() failed 4/6 hunks.
 *
 * This version therefore does NOT touch mtk_tx_map() at all. Instead:
 *   - a per-CPU byte mtk_extdev_fport is set to PSE_PPE0_PORT for the duration
 *     of one synchronous ndo_start_xmit() call;
 *   - mtk_tx_set_dma_desc_v2() reads it via mtk_extdev_get_fport() and writes
 *     that value into txd4[11:8] instead of the mac->id derived GDM port;
 *   - the normal mtk_start_xmit() -> mtk_tx_map() path does all the ring work,
 *     whatever its internal signature happens to be in this kernel.
 *
 * The only two anchors in mtk_eth_soc.c are the forward-port switch (proven to
 * apply in the failing build log) and the trailing #include (also proven).
 *
 * skb ownership: mtk_start_xmit() hands the skb to the TX ring; on its drop
 * path it frees the skb. Either way the caller MUST NOT touch it again and
 * MUST return RX_HANDLER_CONSUMED.
 */

#include <linux/percpu.h>

/* Forward declarations: this file is #included into mtk_eth_soc.c, so its own
 * prototypes are not otherwise visible (kernel -Wmissing-prototypes). */
u8 mtk_extdev_get_fport(void);
int mtk_ppe_extdev_inject(struct mtk_eth *eth, struct sk_buff *skb);

#if IS_ENABLED(CONFIG_NET_MEDIATEK_PPE_EXTDEV)

DEFINE_PER_CPU(u8, mtk_extdev_fport);

/* Called from mtk_tx_set_dma_desc_v2() for EVERY TX descriptor. A block-scope
 * prototype there avoids adding a new #include / declaration hunk to
 * mtk_eth_soc.h, which keeps the patch to exactly two mtk_eth_soc.c hunks. */
u8 mtk_extdev_get_fport(void)
{
	return this_cpu_read(mtk_extdev_fport);
}

/**
 * mtk_ppe_extdev_inject - hand an unmodified skb to the PPE lookup engine
 * @eth: mtk_eth context
 * @skb: original (pre-NAT, pre-netfilter) packet received on a USB/5G netdev
 *
 * Returns 0 when the skb was submitted to the TX ring (caller must CONSUME),
 * negative when the caller should fall back to the software receive path.
 */
int mtk_ppe_extdev_inject(struct mtk_eth *eth, struct sk_buff *skb)
{
	struct net_device *dev;
	struct mtk_tx_ring *ring;
	int tx_num;

	if (unlikely(!eth || !skb))
		return -EINVAL;

	/* Carrier netdev for BQL / txd_info.qid accounting. The descriptor's
	 * FPORT is overridden to PSE_PPE0_PORT, so nothing leaves on this MAC. */
	dev = eth->netdev[0];
	if (unlikely(!dev))
		return -ENODEV;

	/* Startup gate (translation-unit-local equivalent of ed->hw_ready).
	 * mtk_ppe_extdev_init() runs in the PROBE path, before register_netdev()
	 * and before mtk_open() allocates the QDMA TX ring / starts the PPE.
	 * netif_running() only becomes true once ndo_open succeeded, which is
	 * the same point where the notifier sets ed->hw_ready. Without this,
	 * an early modem packet could submit a descriptor to an unallocated
	 * ring and panic the box into a watchdog reset loop. */
	if (unlikely(!netif_running(dev)))
		return -EAGAIN;

	if (unlikely(test_bit(MTK_RESETTING, &eth->state)))
		return -ENETDOWN;

	/* PPE cannot segment; caller already rejects GSO, double-check here. */
	if (unlikely(skb_is_gso(skb)))
		return -EOPNOTSUPP;
	/* Keep only the single-descriptor case: a fragmented skb would need the
	 * SG loop to also carry the override (it does, but the extra DMA maps
	 * are not worth it for a modem flow). */
	if (unlikely(skb_is_nonlinear(skb)))
		return -EOPNOTSUPP;

	/* Queue 0 is the unrestricted non-DSA QDMA queue and is always valid
	 * for netdev_get_tx_queue() inside mtk_start_xmit(). */
	skb_set_queue_mapping(skb, 0);
	skb->dev = dev;

	/* Lock-free pre-check. mtk_start_xmit() takes eth->page_lock itself and
	 * would deadlock if we held it. The tiny race only costs one packet,
	 * which TCP retransmits; the GC stale detector also covers it. */
	ring = &eth->tx_ring;
	tx_num = mtk_cal_txd_req(eth, skb);
	if (unlikely(atomic_read(&ring->free_count) <= tx_num + 4))
		return -EAGAIN;

	/* mtk_start_xmit() disables preemption (spin_lock) while it runs
	 * mtk_tx_map() -> mtk_tx_set_dma_desc_v2(), so the per-CPU value is
	 * read on this same CPU and cannot leak to another CPU's normal TX. */
	preempt_disable();
	__this_cpu_write(mtk_extdev_fport, PSE_PPE0_PORT);
	mtk_start_xmit(skb, dev);
	__this_cpu_write(mtk_extdev_fport, 0);
	preempt_enable();

	return 0;
}

#else  /* !CONFIG_NET_MEDIATEK_PPE_EXTDEV */

/* Stub so mtk_tx_set_dma_desc_v2() links when the feature is compiled out. */
u8 mtk_extdev_get_fport(void)
{
	return 0;
}

#endif /* CONFIG_NET_MEDIATEK_PPE_EXTDEV */
EXTDEV_TX_EOF

        # 两个内核符号：只补 extdev 自己新增的，WED / HW offload 一个都不写。
        # 幂等：已有 =y 或 "# ... is not set" 都统一改写成 =y。
        python3 - "$KCFG" <<'PY'
import pathlib, re, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
for sym in ('CONFIG_NF_CONNTRACK', 'CONFIG_NET_MEDIATEK_PPE_EXTDEV'):
    pat = re.compile(r'(?m)^#?\s*' + re.escape(sym) + r'(?:=.*| is not set)\s*$')
    line = sym + '=y'
    s = pat.sub(line, s) if pat.search(s) else s.rstrip('\n') + '\n' + line + '\n'
p.write_text(s)
print('[extdev] kconfig: NF_CONNTRACK + PPE_EXTDEV = y (WED/HW offload untouched)')
PY

        # built-in 模块参数只能经 sysfs 写（modules.d 对 built-in 无效）。
        # 排在 99-sonic-fullcone 之前执行；两者改的东西完全不相交。
        mkdir -p package/base-files/files/etc/uci-defaults
        cat > package/base-files/files/etc/uci-defaults/96-mtk-ppe-extdev <<'EXTDEV_UCI_EOF'
#!/bin/sh
# mtk_eth is built-in: params live in /sys/module/mtk_eth/parameters/
# Runtime kill switch (no reflash): echo 0 > .../extdev_enable
P=/sys/module/mtk_eth/parameters/extdev_prefix
[ -w "$P" ] && echo '__EXTDEV_PREFIX__' > "$P"
W=/sys/module/mtk_eth/parameters/extdev_wireless
[ -w "$W" ] && echo '__EXTDEV_WIRELESS__' > "$W"
exit 0
EXTDEV_UCI_EOF
        sed -i "s|__EXTDEV_PREFIX__|$EXTDEV_PREFIX|g; s|__EXTDEV_WIRELESS__|$EXTDEV_WIRELESS|g" \
            package/base-files/files/etc/uci-defaults/96-mtk-ppe-extdev
        chmod +x package/base-files/files/etc/uci-defaults/96-mtk-ppe-extdev

        # 只读排障脚本（不写任何配置）
        mkdir -p package/base-files/files/usr/sbin
        cat > package/base-files/files/usr/sbin/verify-extdev.sh <<'EXTDEV_VERIFY_EOF'
#!/bin/sh
say() { printf '\n=== %s ===\n' "$*"; }
say "1. 模块参数（hw_ready 必须为 1 才会注入）"
for p in prefix enable wireless; do
    f="/sys/module/mtk_eth/parameters/extdev_$p"
    [ -r "$f" ] && { printf '  extdev_%-9s = ' "$p"; cat "$f"; }
done
say "2. debugfs 计数（打流时应增长）"
for f in /sys/kernel/debug/mtk_ppe_extdev/*; do
    [ -r "$f" ] && { printf '  %-16s = ' "$(basename "$f")"; cat "$f"; }
done
say "3. PPE 已绑定流"
for p in /sys/kernel/debug/ppe0/bind /sys/kernel/debug/mtk_ppe/bind; do
    [ -r "$p" ] && { printf '  %-30s BND=%s\n' "$p" "$(grep -c BND "$p")"; }
done
say "4. 日志"
dmesg | grep -iE 'extdev|mt7915|wed|ppe' | tail -20
echo "  rx_inject 涨 + stale_out=0 + hw_ready=1 + BND 流 = 硬件真在转发"
echo "  异常时先: echo 0 > /sys/module/mtk_eth/parameters/extdev_enable"
EXTDEV_VERIFY_EOF
        chmod +x package/base-files/files/usr/sbin/verify-extdev.sh

        # ---- 自检 ----------------------------------------------------
        # 1) 补丁完整性：逐 hunk 核对 a/b 侧行数与 hunk 头声明一致
        #    （能发现文件被截断 / 改写；不依赖尚未解包的内核源码）
        python3 - "$PATCH" <<'PY'
import pathlib, re, sys
lines = pathlib.Path(sys.argv[1]).read_text().splitlines()
cur = None; hunk = None; hunks = []
for l in lines:
    if l.startswith('--- a/'):
        cur = l[6:]; hunk = None
    elif l.startswith('+++ b/'):
        pass
    elif l.startswith('@@'):
        m = re.match(r'@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@', l)
        if not m: sys.exit('[extdev] bad hunk header: ' + l)
        hunk = {'f': cur, 'a': 0, 'b': 0,
                'ac': int(m.group(2) or 1), 'bc': int(m.group(4) or 1)}
        hunks.append(hunk)
    elif hunk is not None:
        if l.startswith('\\ No newline'): continue
        if l.startswith('+'): hunk['b'] += 1
        elif l.startswith('-'): hunk['a'] += 1
        elif l.startswith(' '): hunk['a'] += 1; hunk['b'] += 1
        else: hunk = None
if len(hunks) != 8:
    sys.exit('[extdev] expected 8 hunks, got %d' % len(hunks))
for h in hunks:
    if h['a'] != h['ac'] or h['b'] != h['bc']:
        sys.exit('[extdev] hunk count mismatch in %s: %d/%d vs %d/%d' %
                 (h['f'], h['a'], h['ac'], h['b'], h['bc']))
t = pathlib.Path(sys.argv[1]).read_text()
must = ['config NET_MEDIATEK_PPE_EXTDEV', 'mtk_foe_entry_bind_hw',
        'mtk_ppe_extdev_deinit(eth)', '#include "mtk_ppe_extdev_tx.c"',
        '#include "mtk_ppe_extdev.c"', 'PSE_PPE0_PORT',
        'mtk_extdev_get_fport', 'mtk_ppe_extdev_init(eth)']
for k in must:
    if k not in t: sys.exit('[extdev] patch missing: ' + k)
print('[extdev] patch integrity OK (8 hunks, all key additions present)')
PY

        # 2) 源码 / kconfig / uci-defaults 全部就位
        for f in "$FDIR/mtk_ppe_extdev.c" "$FDIR/mtk_ppe_extdev.h" \
                 "$FDIR/mtk_ppe_extdev_tx.c" \
                 package/base-files/files/etc/uci-defaults/96-mtk-ppe-extdev; do
            [ -s "$f" ] || { echo "[extdev] missing $f" >&2; exit 1; }
        done
        grep -qF 'hw_ready' "$FDIR/mtk_ppe_extdev.c" || { echo "[extdev] startup gate missing" >&2; exit 1; }
        grep -qF 'netif_running(dev)' "$FDIR/mtk_ppe_extdev_tx.c" || { echo "[extdev] TX gate missing" >&2; exit 1; }
        grep -qF 'CONFIG_NET_MEDIATEK_PPE_EXTDEV=y' "$KCFG" || { echo "[extdev] kconfig missing" >&2; exit 1; }
        grep -qF 'CONFIG_NF_CONNTRACK=y' "$KCFG" || { echo "[extdev] conntrack missing" >&2; exit 1; }
        grep -qF "$EXTDEV_PREFIX" package/base-files/files/etc/uci-defaults/96-mtk-ppe-extdev || {
            echo "[extdev] uci-defaults prefix mismatch" >&2; exit 1; }

        echo "[extdev] ENABLED: patch + 3 sources + kconfig + sysfs params"
        echo "[extdev] hw_ready gate=ON, stale self-heal=ON, wireless=$EXTDEV_WIRELESS"
        echo "[extdev] kill switch: echo 0 > /sys/module/mtk_eth/parameters/extdev_enable"
        echo "[extdev] verify: /usr/sbin/verify-extdev.sh"
    fi
fi



# =====================================================================
# 用 openwrt-sonic-fullcone 替换 ImmortalWrt 25.12 自带的 fullconenat
# 本文件之外不改仓库任何文件；以下动作都发生在云编译时的源码树/工作区。
#
# 排障开关：把下面一行的 1 改成 0，sonic 段就不执行（前面的 extdev
# 段有独立开关，不受影响）。刷一版基线固件对比：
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
