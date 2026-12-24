# 上汽仓储 VWMS

上汽 VWMS 移动端（https://vwms-pv.saicmotor.com/mobile/）iOS 套壳，
查询 / 入库 / 出库用。登录由用户自己在 App 内完成，Cookie 持久化保持登录，
账号密码经确认后加密保存在本机钥匙串，打开软件到登录页自动填入并自动点登录（有验证码时只填不点，提示手动输；自动点击 30 秒内只一次；账号页可关）。

原生扫码（AVCaptureMetadataOutput 硬件解码）替代网页慢扫描：
扫到车架号后只取后 6 位，优先填入 placeholder 含 VIN 的输入框，触发
input/change、Enter、blur 促使页面自动查询，同时复制到剪贴板；
不自动提交，确认提交由用户自己操作。

工具条「快捷」一键直达入库扫描/出库扫描/库存查询/下线扫描/
入库检查/出库PDI检查（宽容文字匹配一、二级菜单，真实触摸/指针
事件序列逐层祖先点击、轮询等待；在二级/操作页找不到入口时自动
返回上一级重试，最多 2 级；失败按卡住的步骤提示）。

- bundle：com.shidongliang.vwms
- 最低 iOS 17，未签名 IPA，Sideloadly / AltStore 自签
