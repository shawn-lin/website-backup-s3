# website-backup-s3

網站備份腳本：將網站目錄與 MySQL 資料庫打包成 `tar.gz`，並上傳到 AWS S3 Bucket。

## 功能

- 一次打包網站目錄（`APP_DIR`）與指定資料庫（`MYSQL_DATABASE`）
- 支援排除項目（`APP_EXCLUDE`）
- 上傳到 AWS S3 Bucket，依備份日期分目錄（`YYYYmmdd/<網站名稱>_HHMMSS.tar.gz`）
- 一個 conf 檔代表一個網站，可一次備份多個網站；單一網站失敗不影響其他網站
- 上傳 S3 失敗時最多嘗試 3 次（間隔 60、120 秒），每次失敗都會把 aws 回傳的訊息寫入 log；結束時列出失敗的網站名稱
- 資料庫密碼透過暫存設定檔傳遞，不會出現在命令列；暫存檔在結束後自動清除

## 需求

- Linux + Bash
- `tar`、`gzip`
- `mysqldump`（或 `mariadb-dump`）：`sudo apt install mysql-client` 或 `mariadb-client`
- [AWS CLI](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html)
- 一組可寫入目標 Bucket 的 AWS 金鑰（建議建立專用 IAM 使用者，只授予該 Bucket 的 `s3:PutObject` 權限）

## 快速開始

```bash
# 1. 複製範例設定檔，檔名即為備份檔名前綴
cp conf.d/example.conf conf.d/www.example.com.conf

# 2. 編輯並填入內容
nano conf.d/www.example.com.conf

# 3. 設定檔含密碼與金鑰，限制只有自己能讀取
chmod 600 conf.d/www.example.com.conf

# 4. 執行備份
./backup.sh
```

## 用法

```bash
./backup.sh                              # 備份 conf.d/*.conf（略過 example.conf）
./backup.sh conf.d/www.example.com.conf  # 只備份指定的 conf（可指定多個）
```

任何網站備份失敗時，腳本結束碼為非 0，方便搭配 cron 或監控使用。

## 設定檔說明

設定檔放在 `conf.d/`，範例見 [conf.d/example.conf](conf.d/example.conf)。

| 欄位 | 必填 | 說明 |
|---|---|---|
| `APP_DIR` | 是 | 要備份的網站目錄（絕對路徑） |
| `APP_EXCLUDE` | 否 | 排除項目，以逗號分隔，路徑相對於 `APP_DIR` 根目錄，例如 `.git,.env,vendor,storage/logs`（詳見下方說明） |
| `MYSQL_HOST` | 否 | 資料庫主機，留空使用預設值 |
| `MYSQL_PORT` | 否 | 資料庫埠號，留空使用預設值 |
| `MYSQL_USERNAME` | 是 | 資料庫帳號 |
| `MYSQL_PASSWORD` | 否 | 資料庫密碼（允許為空） |
| `MYSQL_DATABASE` | 是 | 要備份的資料庫名稱 |
| `AWS_S3_BUCKET` | 是 | S3 Bucket 名稱 |
| `AWS_ACCESS_KEY_ID` | 是 | AWS 存取金鑰 ID |
| `AWS_SECRET_ACCESS_KEY` | 是 | AWS 私密存取金鑰 |
| `AWS_DEFAULT_REGION` | 是 | Bucket 所在區域，例如 `ap-northeast-1` |
| `BACKUP_TMP_DIR` | 否 | 暫存目錄，預設 `/tmp` |

### APP_EXCLUDE 規則

- 每一項都是**相對於 `APP_DIR` 根目錄**的路徑，只比對該位置。
  例如 `APP_DIR=/var/www/site`、`APP_EXCLUDE=vendor` 只排除 `/var/www/site/vendor`，不會排除 `/var/www/site/sub/vendor`。
- 開頭的 `./` 或 `/`、結尾的 `/` 可寫可不寫，`vendor`、`./vendor`、`/vendor/` 等效。
- 子目錄請寫完整相對路徑，例如 `storage/logs`、`public/uploads/tmp`。
- 萬用字元 `*` 可跨目錄比對，例如 `*.log` 會排除所有 `.log` 檔。

> 設定檔是以 shell 語法載入的。值含空白或特殊字元（`$ " \ ! *` 等）時，請用單引號包住，
> 例如 `MYSQL_PASSWORD='p@ss$word'`。

## 備份檔命名與內容

壓縮檔名稱為「設定檔名稱（去掉 `.conf`）`_備份時間（HHMMSS）.tar.gz`」，放在 Bucket 內以**備份當天日期**（`YYYYmmdd`）命名的目錄下。

例如 `conf.d/www.example.com.conf` 在 2026-12-15 03:00:00 備份後：

```
s3://<bucket>/20261215/www.example.com_030000.tar.gz
```

同一天所有網站的備份會放在同一個日期目錄：

```
<bucket>/
└── 20261215/
    ├── www.example.com_030000.tar.gz
    └── www.another-site.com_030045.tar.gz
```

> 日期與時間以執行腳本那台主機的本地時間為準。檔名含時間，同一天重複執行不會覆蓋先前的備份。

壓縮檔內部結構：

```
www.example.com/
├── app/                          # APP_DIR 的內容（已排除 APP_EXCLUDE）
└── database/
    └── <MYSQL_DATABASE>.sql      # 資料庫匯出檔
```

## 還原

```bash
# 從 S3 下載並解壓縮
aws s3 cp s3://<bucket>/20261215/www.example.com_030000.tar.gz .
tar xzf www.example.com_030000.tar.gz

# 還原網站檔案
cp -a www.example.com/app/. /path/to/site/

# 還原資料庫
mysql -u <user> -p <database> < www.example.com/database/<database>.sql
```

## 排程（cron）

每天凌晨 3 點備份，並將輸出寫入 log：

```cron
0 3 * * * /path/to/backup.sh >> /var/log/website-backup.log 2>&1
```

## 安全注意事項

- `conf.d/*.conf` 含資料庫密碼與 AWS 金鑰，已被 `.gitignore` 排除（僅保留 `example.conf`），請勿提交到版本控制。
- 設定檔權限請設為 `600`，否則腳本會顯示警告。
- 建議使用權限最小化的 IAM 使用者，並定期輪替金鑰。
- 資料庫匯出使用 `--single-transaction`，適用 InnoDB。若遇到 MySQL 8 的 `PROCESS privilege` 錯誤，
  可在 `backup.sh` 的 mysqldump 參數加上 `--no-tablespaces`，或為資料庫帳號授予 `PROCESS` 權限。
