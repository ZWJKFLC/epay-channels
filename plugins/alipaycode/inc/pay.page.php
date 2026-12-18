<?php
if(!defined('IN_PLUGIN'))exit();?>
<!DOCTYPE html>
<html lang="zh">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <meta http-equiv="X-UA-Compatible" content="ie=edge">
    <title>收银台</title>
    <script src="//gw.alipayobjects.com/as/g/h5-lib/alipayjsapi/3.1.1/alipayjsapi.min.js"></script>
</head>
<body>
<div id="fallback" style="display:none;text-align:center;padding:40px 20px;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,sans-serif;">
    <h3 style="color:#1677ff;margin-bottom:12px;">正在拉起支付宝收银台...</h3>
    <p style="color:#ff4d4f;font-size:14px;margin-bottom:24px;">付款时请勿填写或修改转账备注，否则无法自动到账</p>
    <a id="openAlipayBtn" href="javascript:void(0);" style="display:inline-block;background:#1677ff;color:#fff;text-decoration:none;padding:12px 28px;border-radius:6px;font-size:16px;">点击打开支付宝付款</a>
</div>
<script>
    var userId = "<?php echo trim($channel['appmchid'])?>";
    var money = "<?php echo $order['realmoney']?>";
    var remark = "请勿添加备注-<?php echo $order['trade_no']?>";

    function returnApp() {
        if (window.AlipayJSBridge) {
            AlipayJSBridge.call("exitApp");
        }
    }

    function buildSchemeUrl() {
        var bizData = JSON.stringify({
            s: "money",
            u: userId,
            a: money,
            m: remark
        });
        return "alipays://platformapi/startapp?appId=20000123&actionType=scan&biz_data=" + encodeURIComponent(bizData);
    }

    function startTransfer() {
        try {
            var a = {
                actionType: "scan",
                u: userId,
                a: money,
                m: remark,
                biz_data: {
                    s: "money",
                    u: userId,
                    a: money,
                    m: remark
                }
            };
        } catch (b) {
            returnApp();
            return;
        }
        AlipayJSBridge.call("startApp", {
            appId: "20000123",
            param: a
        }, function (res) { });
    }

    if (window.AlipayJSBridge) {
        startTransfer();
    } else {
        document.addEventListener("AlipayJSBridgeReady", startTransfer, false);
        // 若用户在普通手机浏览器直接打开了该链接，回退为 URL Scheme 唤起支付宝内置浏览器重新进入本页
        setTimeout(function () {
            if (!window.AlipayJSBridge) {
                var wrapScheme = "alipays://platformapi/startapp?appId=20000067&url=" + encodeURIComponent(window.location.href);
                var btn = document.getElementById("openAlipayBtn");
                btn.href = wrapScheme;
                document.getElementById("fallback").style.display = "block";
                window.location.href = wrapScheme;
            }
        }, 600);
    }

    document.addEventListener("resume", function (a) {
        returnApp();
    });
</script>
</body>
</html>