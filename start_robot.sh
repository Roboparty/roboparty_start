#!/bin/bash

# SPDX-License-Identifier: GPL-3.0
# Copyright (C) 2025-2026 Luo1imasi
# Copyright (C) 2025-2026 wentywenty

# 颜色定义，用于美化输出
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m' # 无颜色

# 函数：打印成功消息
print_success() {
    echo -e "${GREEN}$1${NC}"
}

# 函数：打印提示消息
print_info() {
    echo -e "${YELLOW}$1${NC}"
}

# 函数：打印错误消息
print_error() {
    echo -e "${RED}$1${NC}"
}

show_usage() {
    echo "用法: $0 [--robot ROBOT] [--policy POLICY] [--foreground]"
    echo "      $0 [ROBOT] [POLICY]"
    echo
    echo "默认: robot 从 /etc/roboparty/product.json 读取，policy=default；ROS 自动检测，仅支持 Humble、Jazzy"
    echo "示例: $0 --robot rpo --policy amp"
    echo "示例: $0 rpo beyondmimic"
    echo
    echo "环境变量 JOY_SOURCE=app|physical：不设时跟着 rp-joy-bridge 走——"
    echo "桥在就把 /joy 交给桥（不起 joy_node），否则起 joy_node。"
}

validate_name() {
    local label=$1
    local value=$2

    if [[ ! "$value" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]]; then
        print_error "$label 必须以字母或数字开头，且只能包含字母、数字、下划线、短横线和点: $value"
        exit 1
    fi
}

ROBOT=""
POLICY="default"
ROBOT_SET=0
POLICY_SET=0
FOREGROUND=0
PIDS=()

while [ $# -gt 0 ]; do
    case "$1" in
        --robot|-r)
            if [ $# -lt 2 ]; then
                print_error "缺少 --robot 参数值"
                show_usage
                exit 1
            fi
            ROBOT="$2"
            ROBOT_SET=1
            shift 2
            ;;
        --policy|-p)
            if [ $# -lt 2 ]; then
                print_error "缺少 --policy 参数值"
                show_usage
                exit 1
            fi
            POLICY="$2"
            POLICY_SET=1
            shift 2
            ;;
        --foreground)
            FOREGROUND=1
            shift
            ;;
        --help|-h)
            show_usage
            exit 0
            ;;
        *)
            if [ "$ROBOT_SET" -eq 0 ]; then
                ROBOT="$1"
                ROBOT_SET=1
            elif [ "$POLICY_SET" -eq 0 ]; then
                POLICY="$1"
                POLICY_SET=1
            else
                print_error "未知参数: $1"
                show_usage
                exit 1
            fi
            shift
            ;;
    esac
done

if [ -z "$ROBOT" ]; then
    if command -v roboparty-product >/dev/null 2>&1; then
        ROBOT="$(roboparty-product profile)" || {
            print_error "产品配置无效；请先在 TUI 完成产品初始化，或显式传入 --robot"
            exit 1
        }
    else
        print_error "未找到 roboparty-product；请显式传入 --robot，或安装 roboparty-product"
        exit 1
    fi
fi

validate_name "robot" "$ROBOT"
validate_name "policy" "$POLICY"

export ROBOT_CONTROL_ISOLATION="${ROBOT_CONTROL_ISOLATION:-isolated}"
CONTROL_LOCK="${ROBOPARTY_CONTROL_LOCK:-/dev/shm/roboparty-control.lock}"

# 函数：启动组件并检查（先启动ROS节点，再设置实时优先级）
start_component() {
    local session_name=$1
    local launch_cmd=$2
    local node_name=$3
    local sleep_time=$4
    local required=${5:-1}

    print_info "启动 $session_name ..."
    local lock_held="${ROBOPARTY_CONTROL_LOCK_HELD:-0}"
    if [ "$session_name" = "inference_session" ] && [ "$lock_held" != "1" ]; then
        if ! flock -n "$CONTROL_LOCK" true; then
            print_error "机器人正被运控或维护任务占用（$CONTROL_LOCK）；请先停止运控/维护任务"
            return 1
        fi
    fi
    local screen_args=(-dmS "$session_name")
    local authenticate=""
    if [ "$FOREGROUND" != "1" ] && [ "$session_name" = "inference_session" ] && [ "$ROBOT_CONTROL_ISOLATION" = "isolated" ] && [ "$EUID" -ne 0 ]; then
        if [ -t 0 ] && [ -t 1 ]; then
            print_info "请在会话内完成 sudo 验证，随后自动转入后台；仅隔离管理程序提权"
            screen_args=(-S "$session_name")
            # sudo credentials belong to this screen's terminal.
            authenticate='sudo -v || exit 1; screen -d "$STY"; '
        else
            print_info "无交互终端，隔离管理程序将使用 sudo 非交互授权"
        fi
    fi
    local inner="${SETUP_CMD}; export RMW_IMPLEMENTATION='$RMW_IMPLEMENTATION'; export RMW_FASTRTPS_USE_QOS_FROM_XML='$RMW_FASTRTPS_USE_QOS_FROM_XML'; export FASTRTPS_DEFAULT_PROFILES_FILE='$FASTRTPS_DEFAULT_PROFILES_FILE'; $launch_cmd"
    if [ "$FOREGROUND" != "1" ]; then
        inner="${inner}; exec bash"
    fi
    if [ "$session_name" = "inference_session" ] && [ "$lock_held" != "1" ]; then
        inner="flock -n $(printf %q "$CONTROL_LOCK") bash -c $(printf %q "$inner")"
    fi
    if [ "$FOREGROUND" = "1" ]; then
        bash -c "$inner" &
        PIDS+=("$!")
    else
        screen "${screen_args[@]}" bash -c "${authenticate}${inner}" || {
            cleanup_sessions
            return 1
        }
    fi
    sleep $sleep_time

    # 节点发现是异步的：这块板子 DDS 发现本身要 2-3 秒，负载高时更久，
    # 固定等几秒会误判成启动失败。按截止时间等 30 秒（每次探测也要几秒，
    # 用次数计会远超标称值），并加 --no-daemon 避免 daemon 缓存。
    local deadline=$((SECONDS + 30))
    until ros2 node list --no-daemon 2>/dev/null | grep -q "$node_name"; do
        if [ "$SECONDS" -ge "$deadline" ]; then
            print_error "$session_name 启动失败！未检测到 $node_name 节点。"
            if [ "$required" != "1" ]; then
                return 1
            fi
            if [ "$FOREGROUND" = "1" ]; then
                for pid in "${PIDS[@]}"; do kill -TERM "$pid" 2>/dev/null || true; done
            else
                cleanup_sessions
            fi
            exit 1
        fi
        sleep 1
    done
}

# 函数：清理所有会话
cleanup_sessions() {
    screen -S inference_session -X quit 2>/dev/null
    screen -S joy_session -X quit 2>/dev/null
    screen -S navigation_session -X quit 2>/dev/null
}

# 函数：启动可选导航（依赖 roboparty-navigation，未安装时静默跳过）
start_navigation() {
    local site="${ROBOPARTY_NAV_SITE:-$BASE_DIR/share/roboparty_navigation/sites/garden/site.yaml}"
    if ! ros2 pkg prefix nav2_localization_adapter >/dev/null 2>&1; then
        print_info "未安装 nav2_localization_adapter，跳过导航"
        return 0
    fi
    if [ ! -f "$site" ]; then
        print_info "导航站点配置不存在: $site，跳过导航"
        return 0
    fi
    print_info "选择导航站点: $site"
    start_component "navigation_session" \
        "ros2 launch nav2_localization_adapter bringup.launch.py site:=$site rviz:=false use_sim_time:=false" \
        "nav2_localization_adapter" 8 0 || \
        print_info "navigation_session 启动失败（可选组件），请查看 screen -r navigation_session"
}

# 函数：详细验证 DDS 配置是否生效
verify_dds_effectiveness() {
    print_info "详细验证 DDS 配置是否生效..."
    sleep 2

    # 1. 检查环境变量
    print_info "检查环境变量..."
    echo "RMW_IMPLEMENTATION: $RMW_IMPLEMENTATION"
    echo "FASTRTPS_DEFAULT_PROFILES_FILE: $FASTRTPS_DEFAULT_PROFILES_FILE"

    # 2. 验证配置文件是否被读取
    print_info "验证配置文件读取..."
    if [ -f "$FASTRTPS_DEFAULT_PROFILES_FILE" ]; then
        print_success "配置文件存在"

        # 检查XML语法
        if command -v xmllint &> /dev/null; then
            if xmllint --noout "$FASTRTPS_DEFAULT_PROFILES_FILE" 2>/dev/null; then
                print_success "XML 格式正确"
            else
                print_error "XML 格式错误"
                xmllint "$FASTRTPS_DEFAULT_PROFILES_FILE"
                return 1
            fi
        fi
    else
        print_error "配置文件不存在: $FASTRTPS_DEFAULT_PROFILES_FILE"
        return 1
    fi

    # 3. 检查进程是否使用了 Fast DDS
    print_info "检查进程 DDS 实现..."
    for node in "inference_node" "joy_node"; do
        local pid=$(pgrep -x "$node" 2>/dev/null)
        if [ -n "$pid" ]; then
            # 检查进程环境变量
            local env_file="/proc/$pid/environ"
            if [ -f "$env_file" ]; then
                if grep -z "FASTRTPS_DEFAULT_PROFILES_FILE" "$env_file" >/dev/null 2>&1; then
                    print_success "$node 环境变量设置正确"
                else
                    print_error "$node 缺少 FASTRTPS_DEFAULT_PROFILES_FILE 环境变量"
                fi

                if grep -z "RMW_IMPLEMENTATION=rmw_fastrtps_cpp" "$env_file" >/dev/null 2>&1; then
                    print_success "$node RMW 实现正确"
                else
                    print_error "$node RMW 实现不正确"
                fi
            fi
        fi
    done

    # 4. 检查共享内存传输
    print_info "检查共享内存传输..."
    local shm_files=$(ls /dev/shm/ 2>/dev/null | grep -E "(fastrtps|fast_dds|rmw)" | wc -l)
    if [ "$shm_files" -gt 0 ]; then
        print_success "共享内存传输活跃 ($shm_files 个文件)"
    else
        print_error "共享内存传输未检测到"
    fi

    # 5. 测试 DDS 发现性能
    print_info "测试 DDS 发现性能..."
    local start_time=$(date +%s%3N)
    ros2 node list >/dev/null 2>&1
    local end_time=$(date +%s%3N)
    local discovery_time=$((end_time - start_time))

    if [ "$discovery_time" -lt 500 ]; then
        print_success "DDS 发现延迟: ${discovery_time}ms (优秀)"
    elif [ "$discovery_time" -lt 1000 ]; then
        print_info "DDS 发现延迟: ${discovery_time}ms (良好)"
    else
        print_error "DDS 发现延迟: ${discovery_time}ms (较慢)"
    fi
}

# 安装前缀优先取 ROBOOS_PREFIX（/etc/roboos/env 或环境变量），其次由脚本位置推导。
# 脚本安装于 Debian 包时为 <prefix>/bin，源码树中为 <repo>/tools。
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
[ -r /etc/roboos/env ] && . /etc/roboos/env
BASE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
if [ -n "${ROBOOS_PREFIX:-}" ] && [ "$SCRIPT_DIR" = "$ROBOOS_PREFIX/bin" ]; then
    BASE_DIR="$ROBOOS_PREFIX"
fi

if [ "$SCRIPT_DIR" = "$BASE_DIR/bin" ]; then
    DEBIAN_MODE=1
    ROBOT_DIR="${ROBOPARTY_ROBOTS_DIR:-$BASE_DIR/share/roboparty_inference/robots}"
    ROS_ENV_FILE="${ROBOPARTY_ROS_ENV:-$BASE_DIR/bin/ros_environment.sh}"
    DDS_PROFILE_FILE="${ROBOPARTY_DDS_PROFILE:-$BASE_DIR/share/rt_fastdds_profile.xml}"
else
    DEBIAN_MODE=0
    ROBOT_DIR="${ROBOPARTY_ROBOTS_DIR:-$BASE_DIR/src/inference/robots}"
    ROS_ENV_FILE="${ROBOPARTY_ROS_ENV:-$BASE_DIR/tools/ros_environment.sh}"
    DDS_PROFILE_FILE="${ROBOPARTY_DDS_PROFILE:-$BASE_DIR/assets/rt_fastdds_profile.xml}"
fi

POLICY_FILE="$POLICY"
if [[ "$POLICY_FILE" != *.yaml ]]; then
    POLICY_FILE="${POLICY_FILE}.yaml"
fi

if [ ! -f "$ROBOT_DIR/$ROBOT/robot.yaml" ]; then
    print_error "机器人配置不存在: $ROBOT_DIR/$ROBOT/robot.yaml"
    exit 1
fi
if [ ! -f "$ROBOT_DIR/$ROBOT/configs/$POLICY_FILE" ]; then
    print_error "推理配置不存在: $ROBOT_DIR/$ROBOT/configs/$POLICY_FILE"
    exit 1
fi

print_info "选择机器人: $ROBOT"
print_info "选择策略: $POLICY"

# 设置 DDS 配置文件
export RMW_IMPLEMENTATION=rmw_fastrtps_cpp
export RMW_FASTRTPS_USE_QOS_FROM_XML=1
export FASTRTPS_DEFAULT_PROFILES_FILE="$DDS_PROFILE_FILE"
print_info "设置 DDS 配置文件: $FASTRTPS_DEFAULT_PROFILES_FILE"

# 检查 DDS 配置文件是否存在
if [ ! -f "$FASTRTPS_DEFAULT_PROFILES_FILE" ]; then
    print_error "DDS 配置文件不存在: $FASTRTPS_DEFAULT_PROFILES_FILE"
    exit 1
fi

if [ ! -f "$ROS_ENV_FILE" ]; then
    print_error "ROS 环境脚本不存在: $ROS_ENV_FILE"
    exit 1
fi
source "$ROS_ENV_FILE" || exit 1
setup_ros_environment || exit 1

# 检查 ros2
if ! command -v ros2 &> /dev/null; then
    print_error "ros2 未安装"
    exit 1
fi

# 检查是否已安装screen
if ! command -v screen &> /dev/null; then
    print_error "screen 未安装"
    exit 1
fi

# /joy 只能有一个发布者：不设 JOY_SOURCE 时跟着 rp-joy-bridge 走。
case "${JOY_SOURCE:-}" in
    "" | app | physical) ;;
    *)
        print_error "JOY_SOURCE 只能是 app 或 physical: $JOY_SOURCE"
        exit 1
        ;;
esac

if [ "$DEBIAN_MODE" -eq 0 ]; then
    # 源码工作区：编译并加载 install/setup.bash
    if ! command -v colcon &> /dev/null; then
        print_error "colcon 未安装，请安装 ROS 2 开发工具"
        exit 1
    fi
    cd "$BASE_DIR" || exit 1
    print_info "编译推理包..."
    colcon build --symlink-install || {
        print_error "推理包编译失败"
        exit 1
    }
    source install/setup.bash
    SETUP_CMD="source install/setup.bash"
else
    # Debian 安装：直接加载安装前缀环境
    source "$BASE_DIR/setup.bash"
    SETUP_CMD="source $BASE_DIR/setup.bash"
fi


# /joy 只能有一个发布者：装了 rp-joy-bridge 就交给桥（不起 joy_node），否则照旧起 joy_node。
# 用 is-enabled 而不是 is-active：开机瞬间桥可能是 activating，按 active 判断会再起一个
# joy_node，等桥起来就是两个发布者。
bridge_managed() {
    if command -v systemctl >/dev/null 2>&1; then
        systemctl is-enabled --quiet rp-joy-bridge 2>/dev/null && return 0
        systemctl is-active --quiet rp-joy-bridge 2>/dev/null && return 0
    fi
    pgrep -f 'python3 -m rp_server\.joy_bridge' >/dev/null 2>&1
}

bridge_running() {
    if command -v systemctl >/dev/null 2>&1; then
        systemctl is-active --quiet rp-joy-bridge 2>/dev/null && return 0
    fi
    pgrep -f 'python3 -m rp_server\.joy_bridge' >/dev/null 2>&1
}

if [ -z "${JOY_SOURCE:-}" ]; then
    if bridge_managed; then
        JOY_SOURCE=app
        print_info "rp-joy-bridge 已安装：/joy 交给桥，本次不起 joy_node"
    else
        JOY_SOURCE=physical
        print_info "没有 rp-joy-bridge：照旧启动 joy_node"
    fi
fi
export JOY_SOURCE

if [ "$JOY_SOURCE" = "app" ]; then
    if ! bridge_running; then
        print_error "/joy 无人发布：rp-joy-bridge 没有运行。先 systemctl start rp-joy-bridge；"
        print_error "若桥已损坏，改用 JOY_SOURCE=physical（需先 systemctl stop rp-joy-bridge）"
        exit 1
    fi
else
    if bridge_running; then
        print_error "rp-joy-bridge 正在发布 /joy，再起 joy_node 会有两个发布者；"
        print_error "用 JOY_SOURCE=app 走桥，或先 systemctl stop rp-joy-bridge"
        exit 1
    fi
fi

# 停止可能正在运行的screen会话
print_info "停止现有相关screen会话..."
cleanup_sessions

if [ "$JOY_SOURCE" = "app" ]; then
    # 上一次 physical 模式留下的 joy_node 就在 joy_session 里，cleanup_sessions 收掉
    # 它需要一点时间；不先等退净，正常的 physical -> app 迁移会被自己卡死。
    for _ in 1 2 3 4; do
        pgrep -x joy_node >/dev/null 2>&1 || break
        sleep 0.5
    done
    if pgrep -x joy_node >/dev/null 2>&1; then
        print_error "检测到手工启动的 joy_node 正在运行，它会和 rp-joy-bridge 抢 /joy；请先停掉它"
        exit 1
    fi
fi
if [ -e /run/roboparty-realtime.lock ]; then
    if ! (flock -x -w 25 9) 9< /run/roboparty-realtime.lock; then
        print_error "上一推理实例仍未退出或未完成恢复，请检查 screen -r inference_session"
        exit 1
    fi
fi

start_component "inference_session" "ros2 launch roboparty_inference inference.launch.py robot:=$ROBOT policy:=$POLICY" "inference_node" 5 || exit 1
if [ "$JOY_SOURCE" = "physical" ]; then
    start_component "joy_session" "ros2 run joy joy_node" "joy_node" 2 || exit 1
fi
start_navigation

# 验证节点的 DDS 配置
verify_dds_effectiveness

if [ "$FOREGROUND" = "1" ]; then
    if [ "$JOY_SOURCE" = "physical" ]; then
        print_success "前台模式：inference/joy/navigation 已启动，等待退出"
    else
        print_success "前台模式：inference/navigation 已启动（/joy 由 rp-joy-bridge 提供），等待退出"
    fi
    status=0
    wait -n || status=$?
    for pid in "${PIDS[@]}"; do kill -TERM "$pid" 2>/dev/null || true; done
    wait || true
    exit "$status"
fi

# 所有组件启动完成
print_success "----------------------------------------"
print_success "所有组件已在后台成功启动！"
print_success "使用以下命令查看各组件输出："
print_success "推理模块: screen -r inference_session"
if [ "$JOY_SOURCE" = "physical" ]; then
    print_success "手柄控制: screen -r joy_session"
else
    print_info "手柄/掌机输入由 rp-joy-bridge 提供（systemctl status rp-joy-bridge）"
fi
print_info "导航模块(如已安装): screen -r navigation_session"
print_success "----------------------------------------"
print_info "若要退出某个screen会话，按Ctrl+A然后按D"
print_info "使用以下命令停止所有组件："
print_info "screen -S inference_session -X quit"
if [ "$JOY_SOURCE" = "physical" ]; then
    print_info "screen -S joy_session -X quit"
fi
print_info "screen -S navigation_session -X quit"
print_success "----------------------------------------"
print_info "手柄控制说明:"
print_info "X键: 使能/失能电机"
print_info "A键: 复位电机"
print_info "B键: 开始/暂停推理"
print_info "Y键: 切换手柄控制/cmd_vel指令控制"
print_info "LB键: 切换策略模式(在beyondmimic/interrupt模式下可用)"
print_info "RB键: 切换运动序列(在beyondmimic模式下可用)"
print_info "右摇杆: 控制前后左右移动"
print_info "LT/RT: 控制转向(左/右旋转)"
