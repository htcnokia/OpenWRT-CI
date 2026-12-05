#!/usr/bin/env bash
# Scripts/ZN-Verify.sh
#
# 在 make defconfig + ZN-FINAL-CONFIG.sh 之后执行。
# 执行位置：OpenWrt 根目录。
#
# 功能：
#   1. 对比 Config/*.txt 中要求的 CONFIG_PACKAGE_xxx=y 与最终 .config
#   2. 检查插件是否被 make defconfig 静默丢弃
#   3. 为缺失插件查找 feeds/package 中名字相近的候选
#   4. 检查 ZN_REQUIRED_PKGS 中的必需包是否存在
#   5. 校验 IP、主机名、主题和固化文件是否真正生效
#
# 环境变量：
#   CFG_DIR
#       配置文件目录，默认：Config
#
#   WRT_CONFIG
#       当前配置名称。
#       例如 WRT_CONFIG=MY-ROUTER 时，会检查 Config/MY-ROUTER.txt
#
#   ZN_REQUIRED_PKGS
#       必需包列表，使用空格分隔。
#       默认：luci-app-homeproxy sing-box
#
#   ZN_VERIFY_IGNORE
#       忽略包名的 Bash 正则表达式。
#       默认忽略常见的 Wi-Fi、USB 和 sqm-scripts-nss 相关包。
#
#   WRT_IP
#       期望写入 config_generate 的默认 IP。
#
#   WRT_NAME
#       期望写入 config_generate 的默认主机名。
#
#   WRT_THEME
#       期望启用的 LuCI 主题名称，不包含 luci-theme- 前缀。
#
# 示例：
#   WRT_CONFIG=AX3000 \
#   ZN_REQUIRED_PKGS="luci-app-homeproxy sing-box" \
#   bash Scripts/ZN-Verify.sh

set -uo pipefail

# ---------------------------------------------------------------------
# 基础变量
# ---------------------------------------------------------------------

ROOT_DIR="$(pwd)"
CFG_DIR="${CFG_DIR:-Config}"
WRT_CONFIG="${WRT_CONFIG:-}"

REQUIRED="${ZN_REQUIRED_PKGS:-luci-app-homeproxy sing-box}"

# 这里的正则只用于“额外忽略”检查。
# 被配置文件明确写成 CONFIG_PACKAGE_xxx=n 的包，无论是否匹配该正则，
# 都会被视为有意关闭，不会产生缺失告警。
DEFAULT_IGNORE_REGEX='^(luci-app-(wifi|usb)|kmod-.*(wifi|usb)|.*-(wifi|usb)|sqm-scripts-nss)$'
IGNORE="${ZN_VERIFY_IGNORE:-$DEFAULT_IGNORE_REGEX}"

SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/null}"

WARN=()
FAIL=()

# ---------------------------------------------------------------------
# 工具函数
# ---------------------------------------------------------------------

add_warning() {
    local message="$1"

    WARN+=("$message")

    # GitHub Actions 告警格式。
    # 去掉换行，避免破坏 GitHub 命令格式。
    message="${message//$'\n'/ }"
    echo "::warning title=ZN-Verify::$message"
}

add_failure() {
    local message="$1"

    FAIL+=("$message")

    message="${message//$'\n'/ }"
    echo "::error title=ZN-Verify::$message"
}

# 精确读取 .config 中某个 CONFIG_PACKAGE_xxx 的值。
#
# 返回：
#   0：配置值为 y 或 m
#   1：配置值不存在，或者值不是 y/m
#
# 用 awk 而不是 grep -E，是为了避免包名中的 +、.、[ 等字符
# 被解释为正则表达式。
config_package_enabled() {
    local package="$1"
    local key="CONFIG_PACKAGE_${package}"

    awk -F= -v wanted="$key" '
        $1 == wanted && ($2 == "y" || $2 == "m") {
            found = 1
            exit
        }
        END {
            exit(found ? 0 : 1)
        }
    ' .config
}

# 精确判断某个包是否被显式写成 =n。
config_package_disabled() {
    local package="$1"
    local key="CONFIG_PACKAGE_${package}"

    awk -F= -v wanted="$key" '
        $1 == wanted && $2 == "n" {
            found = 1
            exit
        }
        END {
            exit(found ? 0 : 1)
        }
    ' .config
}

# 从文本配置中提取 CONFIG_PACKAGE_xxx=y 的包名。
extract_requested_packages() {
    awk '
        /^CONFIG_PACKAGE_[^=]+=y[[:space:]]*$/ {
            line = $0
            sub(/^CONFIG_PACKAGE_/, "", line)
            sub(/=y[[:space:]]*$/, "", line)
            print line
        }
    '
}

# ---------------------------------------------------------------------
# 前置检查
# ---------------------------------------------------------------------

if [[ ! -f ".config" ]]; then
    add_failure "找不到 OpenWrt 根目录下的 .config，请先执行 make defconfig"
fi

if [[ ! -d "$CFG_DIR" ]]; then
    add_failure "找不到配置目录：$CFG_DIR"
fi

if [[ "${#FAIL[@]}" -gt 0 ]]; then
    echo "[ZN-Verify] 前置检查失败，无法继续"
    exit 1
fi

# ---------------------------------------------------------------------
# 1. 插件是否被 make defconfig 静默丢弃
# ---------------------------------------------------------------------

REQ_FILES=()

# WRT_CONFIG 为空时不加入 “Config/.txt”。
if [[ -n "$WRT_CONFIG" ]]; then
    REQ_FILES+=("$CFG_DIR/${WRT_CONFIG}.txt")
fi

# 测试配置不检查通用配置，保持原脚本逻辑。
if [[ "${WRT_CONFIG,,}" != *"test"* ]]; then
    REQ_FILES+=("$CFG_DIR/ZN-GENERAL.txt")
fi

if [[ -f "$CFG_DIR/PRIVATE.txt" ]]; then
    REQ_FILES+=("$CFG_DIR/PRIVATE.txt")
fi

REQUESTED=()

if [[ "${#REQ_FILES[@]}" -gt 0 ]]; then
    # 只读取实际存在的文件，避免 cat 的错误信息污染日志。
    EXISTING_REQ_FILES=()

    for file in "${REQ_FILES[@]}"; do
        if [[ -f "$file" ]]; then
            EXISTING_REQ_FILES+=("$file")
        else
            add_warning "找不到配置文件：$file"
        fi
    done

    if [[ "${#EXISTING_REQ_FILES[@]}" -gt 0 ]]; then
        mapfile -t REQUESTED < <(
            cat "${EXISTING_REQ_FILES[@]}" \
                | extract_requested_packages \
                | sort -u
        )
    fi
fi

MISSING=()

for package in "${REQUESTED[@]}"; do
    [[ -z "$package" ]] && continue

    # 额外忽略规则。
    if [[ -n "$IGNORE" ]] && [[ "$package" =~ $IGNORE ]]; then
        continue
    fi

    # 配置文件中显式写成 =n，视为有意关闭。
    if config_package_disabled "$package"; then
        continue
    fi

    # 只有 y/m 才视为最终配置中启用。
    if ! config_package_enabled "$package"; then
        MISSING+=("$package")
    fi
done

for package in "${MISSING[@]}"; do
    core="${package#luci-app-}"
    core="${core#luci-theme-}"
    core="${core#luci-i18n-}"

    candidates=""

    # 只有 core 非空时才执行候选查找。
    if [[ -n "$core" ]]; then
        # 使用 core 的第一段作为候选关键词。
        candidate_key="${core%%-*}"

        if [[ -n "$candidate_key" ]]; then
            candidates="$(
                find ./feeds ./package \
                    -maxdepth 4 \
                    -type d \
                    -iname "*${candidate_key}*" \
                    -print 2>/dev/null \
                | sed 's#.*/##' \
                | sort -u \
                | head -n 3 \
                | tr '\n' ' '
            )"
        fi
    fi

    message="插件 \`$package\` 被 make defconfig 丢弃（上游可能改名、删除或改变了依赖）"

    if [[ -n "$candidates" ]]; then
        message+="；相近候选：$candidates"
    fi

    add_warning "$message"
done

# ---------------------------------------------------------------------
# 1.1 必需包检查
# ---------------------------------------------------------------------

REQUIRED_PACKAGES=()

# 将空格分隔的必需包列表转换为数组。
read -r -a REQUIRED_PACKAGES <<< "$REQUIRED"

for package in "${REQUIRED_PACKAGES[@]}"; do
    [[ -z "$package" ]] && continue

    if ! config_package_enabled "$package"; then
        add_failure "必需组件 $package 不在最终配置中，终止编译"
    fi
done

# ---------------------------------------------------------------------
# 2. 第三方包软失败记录
# ---------------------------------------------------------------------

if [[ -s ".zn-soft-fail" ]]; then
    while IFS= read -r package_name || [[ -n "$package_name" ]]; do
        # 忽略空行。
        [[ -z "$package_name" ]] && continue

        # 去除首尾空白。
        package_name="${package_name#"${package_name%%[![:space:]]*}"}"
        package_name="${package_name%"${package_name##*[![:space:]]}"}"

        [[ -z "$package_name" ]] && continue

        WARN+=("第三方包 \`$package_name\` 获取失败，已跳过")
    done < ".zn-soft-fail"
fi

# ---------------------------------------------------------------------
# 3. 定制是否生效
# ---------------------------------------------------------------------

CFG_GEN="./package/base-files/files/bin/config_generate"

if [[ -f "$CFG_GEN" ]]; then
    if [[ -n "${WRT_IP:-}" ]]; then
        if ! grep -qF -- "$WRT_IP" "$CFG_GEN"; then
            add_warning "默认 IP $WRT_IP 未写入 config_generate（上游可能修改了文件结构）"
        fi
    fi

    if [[ -n "${WRT_NAME:-}" ]]; then
        # 不限定必须是 hostname='xxx' 这一种写法，
        # 兼容 hostname="$WRT_NAME" 或其他等价写法。
        if ! grep -qF -- "$WRT_NAME" "$CFG_GEN"; then
            add_warning "默认主机名 $WRT_NAME 未写入 config_generate"
        fi
    fi
else
    add_warning "找不到 config_generate，IP/主机名定制无法验证：$CFG_GEN"
fi

# ---------------------------------------------------------------------
# 3.1 默认主题检查
# ---------------------------------------------------------------------

if [[ -n "${WRT_THEME:-}" ]]; then
    theme_package="luci-theme-${WRT_THEME}"

    if ! config_package_enabled "$theme_package"; then
        add_warning "默认主题 $theme_package 不在最终配置中"
    fi
fi

# ---------------------------------------------------------------------
# 4. 固化文件是否就位
# ---------------------------------------------------------------------

EXPECTED_FILES=(
    "./files/usr/bin/manage_ipv6.sh"
)

for file in "${EXPECTED_FILES[@]}"; do
    if [[ ! -e "$file" ]]; then
        relative_path="${file#./files/}"
        add_warning "固化文件缺失：files/$relative_path（Scripts/ 下的源文件是否已上传）"
    fi
done

# ---------------------------------------------------------------------
# 汇报
# ---------------------------------------------------------------------

{
    echo "### ZN-Verify"

    if [[ "${#WARN[@]}" -eq 0 && "${#FAIL[@]}" -eq 0 ]]; then
        echo "配置检查全部通过。"
    else
        for message in "${FAIL[@]}"; do
            echo "- ❌ $message"
        done

        for message in "${WARN[@]}"; do
            echo "- ⚠️ $message"
        done
    fi

    echo
    echo "- 告警：${#WARN[@]}"
    echo "- 致命错误：${#FAIL[@]}"
} >> "$SUMMARY"

if [[ "${#WARN[@]}" -gt 0 && -n "${GITHUB_ENV:-}" ]]; then
    printf 'WRT_VERIFY=%s 项告警（详见 Job Summary）\n' "${#WARN[@]}" >> "$GITHUB_ENV"
fi

echo "[ZN-Verify] 告警 ${#WARN[@]} 项，致命 ${#FAIL[@]} 项"

if [[ "${#FAIL[@]}" -gt 0 ]]; then
    exit 1
fi

exit 0
