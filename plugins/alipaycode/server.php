<?php
if (substr(php_sapi_name(), 0, 3) != 'cli') {
    die("This Programe can only be run in CLI mode");
}
@chdir(dirname(__FILE__));
$nosession = true;
include("../../includes/common.php");

$channelid = isset($argv[1]) ? intval($argv[1]) : exit('支付通道ID不能为空');
$channel = \lib\Channel::get($channelid);
if(!$channel || $channel['plugin'] != 'alipaycode'){
    // 兼容直接传入子通道ID或主通道开启了商户子通道模式
    $subChannel = \lib\Channel::getSub($channelid);
    if($subChannel && $subChannel['plugin'] == 'alipaycode'){
        $channel = $subChannel;
    }else{
        exit('支付通道不存在');
    }
}
$sql = "";
if(!empty($channel['subid'])){
    $sql = " AND subchannel='{$channel['subid']}'";
}elseif(isset($channel['apptoken']) && substr($channel['apptoken'], 0, 1) == '['){
    $channel = \lib\Channel::getSub($channelid);
    if(!$channel || $channel['plugin'] != 'alipaycode') exit('子通道不存在');
    $sql = " AND subchannel='{$channel['subid']}'";
}
$alipay_config = require(PLUGIN_ROOT.$channel['plugin'].'/inc/config.php');
$aop = new \Alipay\AlipayBillService($alipay_config);

// 监控窗口（秒）：覆盖前端 5 分钟有效期 + 5 分钟延迟缓冲（应对守护进程短暂重启或用户卡点支付）
const MONITOR_WINDOW_MINUTES = 10;

/**
 * 从支付宝账务备注中容错提取订单号
 * 兼容：
 * 1. 默认 "请勿添加备注-2026121906375012345" / "请勿修改备注-2026121906375012345"
 * 2. 用户手误在后面追加了备注，如 "请勿添加备注-2026121906375012345 买会员"
 * 3. 纯订单号备注
 */
function matchOrderFromBillItem(array $item, array $pendingMap): ?array {
    if(!isset($item['trans_memo']) || !isset($item['trans_amount'])){
        return null;
    }
    // 仅匹配收入流水（正数金额；若接口返回 direction 字段则校验为收入）
    $amountCents = intval(round(floatval($item['trans_amount']) * 100));
    if($amountCents <= 0){
        return null;
    }
    if(isset($item['direction']) && $item['direction'] !== '' && strpos($item['direction'], '支出') !== false){
        return null;
    }

    $memo = trim((string)$item['trans_memo']);
    if($memo === ''){
        return null;
    }

    // 1. 优先尝试提取标准 19 位纯数字易支付订单号（即使前后混有中文或用户附加备注也能精准定位）
    $candidates = [];
    if(preg_match_all('/(?<!\d)(\d{19})(?!\d)/', $memo, $matches)){
        foreach($matches[1] as $no){
            $candidates[] = $no;
        }
    }
    // 2. 兼容去掉前缀后的完整字符串（防止自定义非19位订单号格式）
    $stripped = trim(preg_replace('/^请勿(添加|修改)备注[-:：\s]*/u', '', $memo));
    if($stripped !== '' && !in_array($stripped, $candidates, true)){
        $candidates[] = $stripped;
    }
    // 3. 兜底：若备注直接包含某个待支付订单号子串
    foreach($candidates as $trade_no){
        if(isset($pendingMap[$trade_no]) && $pendingMap[$trade_no]['cents'] === $amountCents){
            return $pendingMap[$trade_no];
        }
    }
    foreach($pendingMap as $trade_no => $orderInfo){
        if($orderInfo['cents'] === $amountCents && strpos($memo, (string)$trade_no) !== false){
            return $orderInfo;
        }
    }
    return null;
}

echo '['.date('Y-m-d H:i:s').'] 支付宝免签约码支付监控已启动，通道ID: '.$channel['id'].(!empty($channel['subid']) ? ' 子通道ID: '.$channel['subid'] : '').PHP_EOL;

while(true){
    $now = time();
    try{
        $list = $DB->getAll("SELECT trade_no,realmoney,addtime FROM pre_order WHERE channel='{$channel['id']}'{$sql} AND status=0 AND addtime>=DATE_SUB(NOW(), INTERVAL ".MONITOR_WINDOW_MINUTES." MINUTE)");
    }catch(Exception $e){
        echo '['.date('Y-m-d H:i:s').'] 数据库查询异常，尝试重连: '.$e->getMessage().PHP_EOL;
        goto WAIT;
    }

    if(empty($list)){
        goto WAIT;
    }

    // 构建待支付订单哈希表（用分做整数金额比对，杜绝浮点数与小数格式误差）并动态计算最早未支付订单时间
    $pendingMap = [];
    $earliestTime = $now - 180;
    foreach($list as $row){
        $tno = (string)$row['trade_no'];
        $pendingMap[$tno] = [
            'trade_no' => $tno,
            'cents'    => intval(round(floatval($row['realmoney']) * 100)),
        ];
        if(!empty($row['addtime'])){
            $orderTs = strtotime($row['addtime']);
            if($orderTs > 0 && $orderTs < $earliestTime){
                $earliestTime = $orderTs;
            }
        }
    }

    // 账单查询起始时间对齐到最早未支付订单（最多向前追溯 MONITOR_WINDOW_MINUTES + 1 分钟）
    $minAllowedTs = $now - (MONITOR_WINDOW_MINUTES + 1) * 60;
    if($earliestTime < $minAllowedTs){
        $earliestTime = $minAllowedTs;
    }
    $start_time = date('Y-m-d H:i:s', $earliestTime - 10);
    $end_time = date('Y-m-d H:i:s', $now + 60);

    $page_no = 1;
    $page_size = 2000;
    $max_pages = 5;
    $all_details = [];

    try{
        while($page_no <= $max_pages){
            $result = $aop->accountlogQuery($start_time, $end_time, $page_no, $page_size);
            if(!empty($result['detail_list']) && is_array($result['detail_list'])){
                foreach($result['detail_list'] as $d){
                    $all_details[] = $d;
                }
                if(count($result['detail_list']) < $page_size){
                    break;
                }
                $page_no++;
            }else{
                break;
            }
        }
    }catch(Exception $e){
        echo '['.date('Y-m-d H:i:s').'] 查询账务明细失败：'.$e->getMessage().PHP_EOL;
        goto WAIT;
    }

    if(empty($all_details)){
        goto WAIT;
    }

    foreach($all_details as $item){
        $matched = matchOrderFromBillItem($item, $pendingMap);
        if($matched){
            $trade_no = $matched['trade_no'];
            // 防止同一轮重复处理
            unset($pendingMap[$trade_no]);

            $order = $DB->getRow("SELECT A.*,B.name typename,B.showname typeshowname FROM pre_order A left join pre_type B on A.type=B.id WHERE trade_no=:trade_no limit 1", [':trade_no'=>$trade_no]);
            if($order && intval($order['status']) === 0){
                $order['plugin'] = $channel['plugin'];
                $buyer = empty($order['buyer']) ? ($item['other_account'] ?? null) : null;
                $alipay_order_no = $item['alipay_order_no'] ?? ($item['merchant_out_order_no'] ?? $item['iw_account_log_id'] ?? null);
                $trans_dt = !empty($item['trans_dt']) ? $item['trans_dt'] : null;
                processNotify($order, $alipay_order_no, $buyer, null, null, $trans_dt);
                echo '['.date('Y-m-d H:i:s').'] 订单 '.$trade_no.' ('.$item['trans_amount'].'元, 支付宝单号: '.$alipay_order_no.') 支付成功'.PHP_EOL;
            }
        }
    }

    WAIT:
    $elapsed = time() - $now;
    if($elapsed < 3){
        sleep(3 - $elapsed);
    }
}
echo 'stop!';
