#!/bin/sh
# 用法：zn-update.sh [safe|full|check]；默认 safe，不自动重启。
set -eu

LOCK_DIR="/tmp/zn-update.lock"
MODE="${1:-safe}"

if [ "$#" -gt 1 ]; then
	echo "用法：zn-update.sh [safe|full|check]" >&2
	exit 2
fi

case "$MODE" in
	safe|full|check) ;;
	*)
		echo "未知模式：$MODE（可选 safe、full、check）" >&2
		exit 2
		;;
esac

if [ "$(id -u)" -ne 0 ]; then
	echo "ZN-Update 必须以 root 身份运行。" >&2
	exit 1
fi

if ! command -v apk >/dev/null 2>&1; then
	echo "设备上未找到 APK 软件包管理器。" >&2
	exit 1
fi

if ! mkdir "$LOCK_DIR" 2>/dev/null; then
	echo "另一个 ZN-Update 进程可能正在运行。" >&2
	exit 1
fi
trap 'rmdir "$LOCK_DIR" 2>/dev/null || true' EXIT

echo "[ZN-Update] 正在刷新 APK 软件包索引..."
apk update

case "$MODE" in
	check)
		echo "[ZN-Update] 可更新软件包："
		apk list --upgradable
		;;
	safe)
		UPGRADABLE="$(apk list --upgradable --manifest)"
		PROTECTED_PACKAGES="apk"
		while IFS=' ' read -r package _; do
			case "$package" in
				base-files|busybox|busybox-*|procd|procd-*|kernel|kernel-*|kmod-*|\
				libc|libgcc*|libpthread*|musl*|libubox*|libuci*|libubus*|libblobmsg-json*|\
				ubox|ubus|ubusd|netifd|jshn|uci|fstools|fwtool|firewall4|nftables*|\
				dropbear|odhcp6c|odhcpd*|dnsmasq*|rpcd*|uhttpd*|luci-base|luci-mod-*)
					PROTECTED_PACKAGES="$PROTECTED_PACKAGES $package"
					;;
			esac
		done <<EOF
$UPGRADABLE
EOF
		echo "[ZN-Update] 安全模式：跳过 APK、系统基础组件、内核/驱动及网络管理核心包。"
		echo "[ZN-Update] 正在升级其余已安装软件包..."
		# 清单每行第一欄為套件名稱，供 --ignore 保留關鍵套件目前版本。
		set -- $PROTECTED_PACKAGES
		apk upgrade --ignore "$@"
		;;
	full)
		echo "[ZN-Update] 全量模式：将升级所有已安装软件包，包括系统组件和内核/驱动。"
		apk upgrade
		;;
esac

echo "[ZN-Update] 软件包升级完成。若更新了系统组件或内核模块，请按需重启；本脚本不会自动重启。"
