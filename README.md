# 上汽仓储 VWMS

上汽 VWMS 移动端（https://vwms-pv.saicmotor.com/mobile/）iOS 套壳，
查询 / 入库 / 出库用。登录由用户自己在 App 内完成，Cookie 持久化保持登录，
账号密码经确认后加密保存在本机钥匙串，登录页自动填入。

原生扫码（AVCaptureMetadataOutput 硬件解码）替代网页慢扫描：
扫到车架号后填入网页当前聚焦的输入框（无聚焦则第一个可见文本框），
同时复制到剪贴板；不自动提交，确认提交由用户自己操作。

- bundle：com.shidongliang.vwms
- 最低 iOS 17，未签名 IPA，Sideloadly / AltStore 自签
