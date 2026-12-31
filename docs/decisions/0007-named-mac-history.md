# 0007 产品名、bundle id 和数据位置

## 背景

产品的英文名是 Mac History，中文名是电脑历史。bundle id 和安装路径一改，已经装好的用户就要重新授权（见 [0001](0001-local-signing.md)），所以公开前一次定好。

## 决定

- 中文界面和中文文字里叫电脑历史。英文文字、应用包和数据文件夹叫 Mac History，程序名是 `MacHistory`。仓库名是 `remember-your-computer-history`。
- bundle id 是 `local.machistory.app`，应用固定装在 `~/Applications/Mac History.app`。后台程序、钥匙串条目和文件的扩展属性都用 `local.machistory` 开头。
- 所有数据放在 `~/Library/Application Support/Mac History/` 一个文件夹下。里面怎么分见[0008](0008-out-of-spotlight.md)。

## 后果

- 从公开的第一个版本起，这个 bundle id 和路径不再改。再改，所有用户都要重新授权。
