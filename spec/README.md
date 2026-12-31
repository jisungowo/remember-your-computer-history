# Mac History 产品规范

这里写 Mac History 要做到什么。每份分两层：**承诺和目标**长期坚持；**产品选择**已经定下，以后可以调整。不写实现机制，也不反映当前的开发进度，这里写的可能还没做到；要改产品，先改这里。

第一次来，先看[产品](product.md)、[采集](capture.md)和[隐私](privacy.md)：记什么、哪些内容会交给 AI。当前版本实际怎么用、有哪些限制，写在仓库的 docs 里。

## 文件

| 文件 | 内容 |
|---|---|
| [product.md](product.md) | 对整个产品成立的要求：是什么、承诺和目标、范围、怎么用 |
| [concepts.md](concepts.md) | 概念的定义。其他文件照它用词 |
| [architecture.md](architecture.md) | 分几层，层与层之间的约定 |
| [capture.md](capture.md) | 记下什么、不记什么、每条记录带哪些事实、没记到时留下什么 |
| [storage.md](storage.md) | 怎样保存、保留多久、怎样删除 |
| [privacy.md](privacy.md) | 什么要遮住，什么会离开本机 |
| [processing.md](processing.md) | 派生数据：统计、摘要 |
| [access.md](access.md) | AI 怎样知道、查询这份记录，怎样替你管理 |
| [interface.md](interface.md) | 界面提供什么 |
| [runtime.md](runtime.md) | 安装、权限、常驻、状态、更新、卸载 |

前三份管整个产品，其余每份管一层；隐私和运行涉及所有层，各成一份。每项要求只写在一个文件里，验收标准写在要求本身里，其他地方需要时链接过去。
