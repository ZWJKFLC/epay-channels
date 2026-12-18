<?php

class alipaycode_plugin
{
	static public $info = [
		'name'        => 'alipaycode', //支付插件英文名称，需和目录名称一致，不能有重复
		'showname'    => '支付宝免签约码支付', //支付插件显示名称
		'author'      => '支付宝', //支付插件作者
		'link'        => 'https://open.alipay.com/', //支付插件作者链接
		'types'       => ['alipay'], //支付插件支持的支付方式，可选的有alipay,qqpay,wxpay,bank
		'inputs' => [ //支付插件要求传入的参数以及参数显示名称，可选的有appid,appkey,appsecret,appurl,appmchid
			'appid' => [
				'name' => '应用APPID',
				'type' => 'input',
				'note' => '',
			],
			'appkey' => [
				'name' => '支付宝公钥',
				'type' => 'textarea',
				'note' => '填错也可以支付成功但会无法回调，如果用公钥证书模式此处留空',
			],
			'appsecret' => [
				'name' => '应用私钥',
				'type' => 'textarea',
				'note' => '',
			],
			'appmchid' => [
				'name' => '支付宝UID',
				'type' => 'input',
				'note' => '2088开头的16位纯数字',
			],
			'apptoken' => [
				'name' => '商户授权token',
				'type' => 'input',
				'note' => '只有第三方应用需要填写，非第三方应用必须留空',
			],
			'appswitch' => [
				'name' => '支付类型',
				'type' => 'select',
				'options' => [0 => '普通转账', 1 => '转账确认单'],
			],
		],
		'note' => '<p>可不签约支付产品，支付宝开放平台应用需要已上线（并添加“账务流水查询”功能），不能开启余额宝自动转入。如果是第三方应用类型，还需要填写商户授权token。</p><p>需添加守护进程，运行目录：<u>[basedir]plugins/alipaycode/</u> 启动命令：<u>php server.php [channel]</u> </p>', //支付密钥填写说明
		'bindwxmp' => false, //是否支持绑定微信公众号
		'bindwxa' => false, //是否支持绑定微信小程序
	];

	// 统一订单有效时长（秒），需与 server.php 监控窗口保持一致
	const ORDER_TIMEOUT = 300;

	// 组装支付宝内打开的转账中转地址
	static private function buildPayUrl(){
		global $siteurl, $conf;
		$base = !empty($conf['alipay_qrcode_url']) ? $conf['alipay_qrcode_url'] : $siteurl;
		return $base.'pay/pay/'.TRADE_NO.'/';
	}

	static public function submit(){
		if(checkalipay()){
			return ['type'=>'jump','url'=>'/pay/pay/'.TRADE_NO.'/'];
		}
		return ['type'=>'jump','url'=>'/pay/qrcode/'.TRADE_NO.'/'];
	}

	static public function mapi(){
		global $siteurl, $device, $mdevice, $method;

		$code_url = self::buildPayUrl();
		// 支付宝客户端内直接跳转账拉起页
		if($mdevice == 'alipay' || checkalipay()){
			return ['type'=>'jump','url'=>$code_url];
		}
		// 显式请求 urlscheme 时返回支付宝唤醒链接
		if($method == 'app' || $method == 'scheme'){
			$scheme = 'alipays://platformapi/startapp?appId=20000067&url='.rawurlencode($code_url);
			return ['type'=>'scheme','page'=>'alipay_qrcode','url'=>$scheme];
		}
		// 常规 API / mapi 统一下单直接返回二维码内容（下游可自行渲染收银台二维码，移动端也可直接转 scheme）
		return ['type'=>'qrcode','page'=>'alipay_qrcode','url'=>$code_url];
	}

	//扫码支付页面
	static public function qrcode(){
		global $siteurl, $cdnpublic, $order, $conf;

		if(checkalipay()){
			return ['type'=>'jump','url'=>'/pay/pay/'.TRADE_NO.'/'];
		}

		$code_url = self::buildPayUrl();
		$paytime = strtotime($order['addtime']) + self::ORDER_TIMEOUT - time();

		include PAY_ROOT.'inc/qrcode.page.php';
		exit;
	}

	static public function pay()
	{
		global $siteurl, $order, $channel, $conf;

		// 已完成或已超时订单拦截，避免用户扫过期码付款导致无法自动回调
		if(isset($order['status']) && intval($order['status']) > 0){
			return ['type'=>'error','msg'=>'该订单已完成支付，请勿重复付款'];
		}
		if(!empty($order['addtime']) && (time() - strtotime($order['addtime']) > self::ORDER_TIMEOUT + 60)){
			return ['type'=>'error','msg'=>'该订单已超时失效，请返回重新发起支付'];
		}
		if(empty($channel['appmchid']) || !preg_match('/^2088\d{12}$/', trim($channel['appmchid']))){
			return ['type'=>'error','msg'=>'收款支付宝UID配置不正确（需为2088开头的16位数字）'];
		}

		if($conf['alipay_wappaylogin']==1){
			$alipay_config = require(PAY_ROOT.'inc/config.php');
			[$user_type, $user_id] = alipay_oauth($alipay_config);
			$blocks = checkBlockUser($user_id, TRADE_NO);
			if($blocks) return $blocks;
		}

		if($channel['appswitch'] == 1){
			$params = [
				'productCode' => 'TRANSFER_TO_ALIPAY_ACCOUNT',
				'bizScene' => 'YUEBAO',
				'transAmount' => $order['realmoney'],
				'remark' => '请勿修改备注-'.$order['trade_no'],
				'businessParams' => [
					'returnUrl' => 'alipays://platformapi/startapp?appId=2021001167654035&nbupdate=syncforce',
				],
				'payeeInfo' => [
					'identity' => trim($channel['appmchid']),
					'identityType' => 'ALIPAY_USER_ID',
				],
			];
			$url = 'https://render.alipay.com/p/yuyan/180020010001206672/rent-index.html?formData='.rawurlencode(json_encode($params, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES | JSON_PRETTY_PRINT));
			header("Location: $url");
			exit;
		}

		include PAY_ROOT.'inc/pay.page.php';
		exit;
	}

}