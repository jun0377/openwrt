#!/bin/sh

# NCM协议处理脚本，用于OpenWrt系统中管理NCM调制解调器连接

# 日志: /var/log/sim/ncm/ncm.log, 超过 1MB 时备份为 ncm.log.rotate(只保留一份), 再从空文件写
NCM_LOG_DIR="/var/log/sim/ncm"
NCM_LOG_FILE="${NCM_LOG_DIR}/ncm.log"
NCM_LOG_MAX_SIZE=1048576
NCM_LOG_BYTES=0

# 初始化日志文件并读入当前大小(每次进程启动只做一次)
ncm_log_init() {
	mkdir -p "$NCM_LOG_DIR" 2>/dev/null
	NCM_LOG_BYTES=0
	[ -f "$NCM_LOG_FILE" ] && NCM_LOG_BYTES=$(wc -c < "$NCM_LOG_FILE" 2>/dev/null | tr -d ' ')
	[ -n "$NCM_LOG_BYTES" ] || NCM_LOG_BYTES=0
}

# 写一行日志, 按进程内累计字节数判断是否需要轮转
ncm_log_write() {
	local line="$1"
	local len

	mkdir -p "$NCM_LOG_DIR" 2>/dev/null
	len=$(( ${#line} + 1 ))
	if [ $((NCM_LOG_BYTES + len)) -gt "$NCM_LOG_MAX_SIZE" ]; then
		mv -f "$NCM_LOG_FILE" "${NCM_LOG_FILE}.rotate" 2>/dev/null
		NCM_LOG_BYTES=0
	fi
	printf '%s\n' "$line" >> "$NCM_LOG_FILE" 2>/dev/null
	NCM_LOG_BYTES=$((NCM_LOG_BYTES + len))
}

# 统一日志出口: 时间戳 + 内容
function _log() {
	ncm_log_write "[$(date '+%Y-%m-%d %H:%M:%S')] $*"
}

ncm_log_init

[ "$1" = "--disable" ] || [ -n "$INCLUDE_ONLY" ] || {
	
	_log "Init..."

	# 加载OpenWrt通用函数库
	. /lib/functions.sh
	# 加载网络接口守护进程协议处理函数
	. ../netifd-proto.sh

	# 初始化协议处理器
	_log "$@"
	init_proto "$@"
}

# NCM协议配置初始化函数
proto_ncm_init_config() {
	
	_log "$FUNCNAME Enter proto_ncm_init_config"

	# 标记此协议不需要物理设备
	no_device=1
	# 标记协议可用
	available=1
	# 添加设备路径配置项
	proto_config_add_string "device:device"
	# 添加接口名称配置项
	proto_config_add_string ifname
	# 添加接入点名称配置项
	proto_config_add_string apn
	# 添加认证方式配置项
	proto_config_add_string auth
	# 添加用户名配置项
	proto_config_add_string username
	# 添加密码配置项
	proto_config_add_string password
	# 添加PIN码配置项
	proto_config_add_string pincode
	# 添加延迟时间配置项
	proto_config_add_string delay
	# 添加工作模式配置项
	proto_config_add_string mode
	# 添加PDP类型配置项（IP/IPV6/IPV4V6）
	proto_config_add_string pdptype
	# 添加源过滤配置项
	proto_config_add_boolean sourcefilter
	# 添加委托配置项
	proto_config_add_boolean delegate
	# 添加配置文件编号配置项
	proto_config_add_int profile
	# 添加默认配置项
	proto_config_add_defaults

	_log "<${ifname}:${device}> $FUNCNAME Exit proto_ncm_init_config"
}

ncm_mask2prefix() {
	local mask="$1"
	local prefix=0
	local octet old_ifs

	old_ifs="$IFS"
	IFS=.
	set -- $mask
	IFS="$old_ifs"

	for octet in "$@"; do
		case "$octet" in
			255) prefix=$((prefix + 8)) ;;
			254) prefix=$((prefix + 7)) ;;
			252) prefix=$((prefix + 6)) ;;
			248) prefix=$((prefix + 5)) ;;
			240) prefix=$((prefix + 4)) ;;
			224) prefix=$((prefix + 3)) ;;
			192) prefix=$((prefix + 2)) ;;
			128) prefix=$((prefix + 1)) ;;
			0) ;;
			*) return 1 ;;
		esac
	done

	echo "$prefix"
}

# 停止track-sim procd实例
function sim_procd_stop()
{
	local ifname="$1"
	[ -n "$ifname" ] || return 1

	. /lib/functions/service.sh

	local service_name="tracker-sim-${ifname}"
	local pid_file="/var/run/${service_name}.pid"

	local SERVICE_NAME="$service_name"
	local SERVICE_PID_FILE="$pid_file"
	local SERVICE_USE_PID=1
	local SERVICE_MATCH_EXEC=

	if service_check /bin/tracker-sim "$ifname"; then
		_log "stop ${service_name}"
		service_stop /bin/tracker-sim "$ifname"
		rm -f "$pid_file"
	fi
}

# 创建track-sim procd实例
function sim_procd_start()
{
	local ifname="$1"
	[ -n "$ifname" ] || return 1

	. /lib/functions/service.sh

	local service_name="tracker-sim-${ifname}"
	local pid_file="/var/run/${service_name}.pid"

	local SERVICE_NAME="$service_name"
	local SERVICE_PID_FILE="$pid_file"
	local SERVICE_DAEMONIZE=1
	local SERVICE_WRITE_PID=1
	local SERVICE_USE_PID=
	local SERVICE_MATCH_EXEC=

	if service_check /bin/tracker-sim "$ifname"; then
		_log "${service_name} already running"
		return 0
	fi

	_log "start ${service_name}"
	service_start /bin/tracker-sim "$ifname"
}

# NCM协议连接建立函数
proto_ncm_setup() {

	_log "Enter proto_ncm_setup"

	# 获取接口名称参数
	local ifname="$1"
	_log "ifname:${ifname}"

	# 停止tracker-sim进程, 避免AT指令串口竞争
	[ ! -z "${ifname}" ] && sim_procd_stop $ifname

	# 声明本地变量用于存储调制解调器相关信息
	local manufacturer devname devpath ifpath
	local ip mask gw prefix

	local device apn auth username password pincode delay mode pdptype profile $PROTO_DEFAULT_OPTIONS
	json_get_vars device apn auth username password pincode delay mode pdptype sourcefilter delegate profile $PROTO_DEFAULT_OPTIONS

	local context_type

	[ "$metric" = "" ] && metric="0"
	# _log "metric:${metric}"

	[ -n "$profile" ] || profile=1
	# _log "profile:${profile}"

	# 检查sysfs中是否已有模组对应信息
	config_load sim
	local enable=$(uci -q get sim.$ifname.enable)
	local sim_disabled=0
	[ -n "$enable" ] && [ "$enable" != "1" ] && [ "$enable" != "true" ] && sim_disabled=1
    config_get sysfs "$ifname" usb
	[ -z "$sysfs" ] && {
		_log "$ifname sysfs is not defined! (uci get sim.$ifname.usb)" 
		# 设备不在位: 标记不可用并阻止 netifd 重启, 不再重试
		proto_set_available "$ifname" 0
		proto_block_restart "$ifname"
		return 1
	}
    [ ! -d "$sysfs" ] && {
		_log "$ifname sysfs is not exist! sysfs:${sysfs}"
		if [ "$sim_disabled" = "1" ]; then
			_log "$ifname is disabled, skip dial retry"
			proto_block_restart "$ifname"
			return 1
		fi
		sleep 15
		# # 设备不在位: 标记不可用并阻止 netifd 重启, 不再重试
		# proto_set_available "$ifname" 0
		# proto_block_restart "$ifname"
		return 1
	}

	_log "$ifname sysfs:${sysfs}"

	# 获取ttyUSB名称
	config_get ttyUSB "$ifname" ttyUSB
	[ -z "$ttyUSB" ] && {
		_log "$ifname ttyUSB is not defined! (uci get sim.$ifname.ttyUSB)"
		# 设备不在位: 标记不可用并阻止 netifd 重启, 不再重试
		proto_set_available "$ifname" 0
		proto_block_restart "$ifname"
		return 1
	}
	[ ! -d "$sysfs/$ttyUSB" ] && {
		_log "$ifname ttyUSB sysfs path is not exist! $sysfs/$ttyUSB"
		# 设备不在位: 标记不可用并阻止 netifd 重启, 不再重试
		proto_set_available "$ifname" 0
		proto_block_restart "$ifname"
		return 1
	}
	ttyUSB=$(ls "$sysfs/$ttyUSB" | grep ttyUSB)
	[ -z "$ttyUSB" ] && {
		_log "$ifname can not find ttyUSB in $sysfs/$ttyUSB"
		if [ "$sim_disabled" = "1" ]; then
			_log "$ifname is disabled, skip dial retry"
			proto_block_restart "$ifname"
			return 1
		fi
		# 设备不在位: 标记不可用并阻止 netifd 重启, 不再重试
		# proto_set_available "$ifname" 0
		# proto_block_restart "$ifname"
		sleep 20
		return 1
	}
	ttyUSB="/dev/${ttyUSB}"
	_log "$ifname $ttyUSB"

	# 接口真实名称,如: eth1 eth2
	interface=$(ls "$sysfs"/*/net/ 2>/dev/null)
	[ -z "$interface" ] && {
		_log "$ifname can not find interface in ${sysfs}"
		# 设备不在位: 标记不可用并阻止 netifd 重启, 不再重试
		proto_set_available "$ifname" 0
		proto_block_restart "$ifname"
		return 1
	}

	_log "$ifname $ttyUSB $interface"

	# 检查是否成功获取接口名称
	[ -n "$interface" ] || {
		_log "The interface could not be found."
		# proto_notify_error "$ifname" NO_IFACE
		# proto_set_available "$ifname" 0		
		return 1
	}

	_log "ifname:${ifname} interface:${interface} device:${device}"

	# 获取模组的VID:PID
	VID=$(cat /sys/bus/usb/devices/$(basename $sysfs)/idVendor)
    [ -z "$VID" ] && { 
		_log "ifname:${ifname} unknown Vendor! "
		# 设备不在位: 标记不可用并阻止 netifd 重启, 不再重试
		proto_set_available "$ifname" 0
		proto_block_restart "$ifname"
		return 1
	}
	PID=$(cat /sys/bus/usb/devices/$(basename $sysfs)/idProduct)
    [ -z "$PID" ] && {
		_log "ifname:${ifname} unknown Product! "
		# 设备不在位: 标记不可用并阻止 netifd 重启, 不再重试
		proto_set_available "$ifname" 0
		proto_block_restart "$ifname"
		return 1
	}

	_log "ifname:${ifname} VID:PID=$VID:$PID"

	# 根据VID:PID加载对应的AT指令脚本
	[ ! -z ${VID} ] && [ ! -z ${PID} ] && {
		ATCMD_FILE=/usr/share/omr/lib/modules/${VID}${PID}/${VID}${PID}.sh
		[ ! -f ${ATCMD_FILE} ] && {
			_log "ifname:${ifname} ${ATCMD_FILE} is not exist!"
			return 1
		}

		_log "ifname:${ifname} ${ATCMD_FILE}"

		# 保存变量, 避免source ATCMD脚本时被顶层的赋值语句清空
		local _saved_ttyUSB="$ttyUSB"
		local _saved_interface="$interface"
		. ${ATCMD_FILE} $ifname
		ttyUSB="$_saved_ttyUSB"
		interface="$_saved_interface"
	}

	# 模组未使能: 关闭模组自动拨号并清除 PDP/IP, 不启动 tracker, 不再尝试拨号
	if [ "$sim_disabled" = "1" ]; then
		_log "ifname:${ifname} sim is disabled by user, stop modem dial and exit"
		if command -v atcmd_disable_dial >/dev/null 2>&1; then
			atcmd_disable_dial ${ttyUSB}
		fi
		rm -f "/tmp/tracker-sim/sim/${ifname}/dial_fail"
		rm -rf "/tmp/tracker-sim/${ifname}"
		proto_block_restart "$ifname"
		return 1
	fi

	# 模组初始化,源码:submodules/openmptcprouter-feeds/omr-tracker/files/usr/share/omr/lib/modules/34663301/34663301.sh
	atcmd_init ${ttyUSB}

	_log "ifname:${ifname} before atcmd_dial"

	# 拨号,源码:submodules/openmptcprouter-feeds/omr-tracker/files/usr/share/omr/lib/modules/34663301/34663301.sh
	# 拨号失败时退出并启动tracker-sim进程, 监控何时可以重新拨号
	if ! atcmd_dial ${ttyUSB}; then
		_log "ifname:${ifname} atcmd_dial failed!"

		# 连续3次拨号失败后复位模组, 让模组重新识别SIM卡
		local fail_dir="/tmp/tracker-sim/sim/${ifname}"
		local fail_file="${fail_dir}/dial_fail"
		mkdir -p "${fail_dir}"
		local fail_count=$(cat "$fail_file" 2>/dev/null)
		case "$fail_count" in
			''|*[!0-9]*) fail_count=0 ;;
		esac
		fail_count=$((fail_count + 1))
		echo "$fail_count" > "$fail_file"
		_log "ifname:${ifname} dial failed ${fail_count} times"

		if [ "$fail_count" -ge 3 ]; then
			_log "ifname:${ifname} dial failed ${fail_count} times, reset now!"
			atcmd_reset "${ttyUSB}"
			sleep 20
			echo 0 > "$fail_file"
		fi

		sim_procd_start ${ifname}
		sleep 15
		return 1
	fi
	rm -f "/tmp/tracker-sim/sim/${ifname}/dial_fail"

	_log "ifname:${ifname} after atcmd_dial"

	# 启动tracker-sim, 进行状态监控
	sim_procd_start ${ifname}

	# 执行dhcp, 最多尝试15秒
	ifconfig ${interface} up
	res="$(udhcpc -i "$interface" -t 5 -T 3 -n -q 2>&1)"
	printf '%s\n' "$res" | while IFS= read -r line; do
		[ -n "$line" ] && _log "ifname:${ifname} interface:${interface} device:${device} $line"
	done

	ip="$(echo "$res" | awk '/lease of/ {print $4; exit}')"
	mask="$(echo "$res" | awk '/ip addr add/ {split($5,a,"/"); print a[2]; exit}')"
	gw="$(echo "$res" | sed -n 's/.*setting default routers:[[:space:]]*//p' | awk '{print $1; exit}')"
	_log "ifname:${ifname} interface:${interface} ip:${ip} mask:${mask} gw:${gw}"
	[ -n "$ip" ] || {
		_log "ifname:${ifname} interface:${interface} DHCP did not return IPv4 address"
		proto_notify_error "$ifname" NO_CARRIER
		return 1
	}
	prefix="$(ncm_mask2prefix "$mask" 2>/dev/null)"
	[ -n "$prefix" ] || {
		_log "ifname:${ifname} interface:${interface} invalid netmask:${mask}"
		proto_notify_error "$ifname" NO_CARRIER
		return 1
	}
	
	# 设置网络接口
	echo "Setting up $ifname"
	_log "ifname:${ifname} interface:${interface} Setting up $ifname"
	# 初始化接口更新（启用）
	proto_init_update "$interface" 1
	proto_add_ipv4_address "$ip" "$prefix"
	[ -n "$gw" ] && proto_add_ipv4_route "0.0.0.0" 0 "$gw"
	# 开始添加协议数据
	proto_add_data
	# 添加制造商信息
	json_add_string "manufacturer" "$manufacturer"
	# 结束数据添加
	proto_close_data
	# 发送接口更新
	proto_send_update "$ifname"

	_log "ifname:${ifname} interface:${interface} device:${device} Exit proto_ncm_setup"
}

# NCM协议连接断开函数
proto_ncm_teardown() {

	local ifname="$1"
	_log "ifname:${ifname} interface:${interface} device:${device} Enter teardown"
	
	sleep 1

	# 更新接口状态为关闭
	# 初始化接口更新（禁用所有）
	proto_init_update "*" 0
	# 发送接口更新
	proto_send_update "$ifname"

	_log "ifname:${ifname} interface:${interface} device:${device} Exit teardown"
}

# 链路禁用: 停止 tracker-sim, 关闭模组拨号并清除模组 IP, 清理临时状态
if [ "$1" = "--disable" ]; then
	name="$2"
	_log "disable ${name}"
	[ -n "$name" ] || exit 1
	. /lib/functions.sh

	# 先停止 tracker-sim, 释放 AT 串口
	sim_procd_stop "$name"

	config_load sim
	config_get sysfs "$name" usb
	config_get ttyUSB "$name" ttyUSB
	if [ -n "$sysfs" ] && [ -d "$sysfs" ] && [ -n "$ttyUSB" ] && [ -d "$sysfs/$ttyUSB" ]; then
		ttynode=$(ls "$sysfs/$ttyUSB" 2>/dev/null | grep ttyUSB | head -n 1)
		if [ -n "$ttynode" ]; then
			ifname="$name"
			ttyUSB="/dev/${ttynode}"
			interface=$(ls "$sysfs"/*/net/ 2>/dev/null | head -n 1)
			VID=$(cat "/sys/bus/usb/devices/$(basename "$sysfs")/idVendor" 2>/dev/null)
			PID=$(cat "/sys/bus/usb/devices/$(basename "$sysfs")/idProduct" 2>/dev/null)
			ATCMD_FILE="/usr/share/omr/lib/modules/${VID}${PID}/${VID}${PID}.sh"
			if [ -n "$VID" ] && [ -n "$PID" ] && [ -f "$ATCMD_FILE" ]; then
				_saved_ttyUSB="$ttyUSB"
				_saved_interface="$interface"
				. "$ATCMD_FILE" "$ifname"
				ttyUSB="$_saved_ttyUSB"
				interface="$_saved_interface"
				if command -v atcmd_disable_dial >/dev/null 2>&1; then
					atcmd_disable_dial "$ttyUSB"
				fi
			else
				_log "disable ${name}: ${ATCMD_FILE} not found"
			fi
		fi
	fi

	rm -rf "/tmp/tracker-sim/${name}"
	rm -rf "/tmp/tracker-sim/sim/${name}"
	exit 0
fi

# 如果不是仅包含模式则注册NCM协议
[ -n "$INCLUDE_ONLY" ] || {
	_log "add protocol ncm"
	add_protocol ncm
}
