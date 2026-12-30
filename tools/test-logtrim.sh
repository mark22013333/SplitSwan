#!/bin/bash
# 輔助程式 logtrim 的副本測試（規格 §5.3）：一般使用者權限即可，不需要 sudo。
#   bash tools/test-logtrim.sh
# logtrim 由包裝程式 splitswan-helper 檢查參數後交給 worker（tools/external-vpn/company-backend，
# 安裝成 /usr/local/libexec/splitswan-company-backend）執行。
# 把 worker 複製一份，log 路徑換成 mktemp 暫存目錄、拿掉 chown root:wheel 與「必須是 root」的檢查，
# 驗證：就地截斷成約 1 MB、inode 不變、沒有空洞、小檔不動、拒絕 symlink／hard link／參數、不留暫存檔。
# 包裝程式只測「帶參數、未知子命令 → exit 2」：這兩條路徑在 exec worker 之前就結束，不會碰到系統檔案。
# 全部只在暫存目錄內操作，結束時清掉；設 KEEP_TMP=1 可保留暫存目錄方便檢查。
set -uo pipefail
REPO="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$REPO/tools/external-vpn/company-backend"
WRAPPER="$REPO/splitswan-helper"
[ -f "$SRC" ] || { echo "找不到 $SRC"; exit 1; }
[ -f "$WRAPPER" ] || { echo "找不到 $WRAPPER"; exit 1; }
RUN=$(mktemp -d "${TMPDIR:-/tmp}/splitswan-logtrim.XXXXXX") || exit 1
if [ "${KEEP_TMP:-0}" = 1 ]; then echo "暫存目錄保留在 $RUN"; else trap 'command rm -r "$RUN"' EXIT; fi

pass=0; fail=0
check() { if [ "$2" = 0 ]; then echo "✅ $1"; pass=$((pass+1)); else echo "❌ $1"; fail=$((fail+1)); fi; }
mk() {  # 情境名 → 產生指向 $RUN/<名>/logdir 的 helper 副本，印出情境目錄
  local d="$RUN/$1"; mkdir -p "$d"
  sed -e "s#^LOGDIR=/var/log/splitswan#LOGDIR=$d/logdir#" \
      -e 's/chown root:wheel "\$LOGDIR" && //' -e 's/chown root:wheel "\$LOGFILE" && //' \
      -e 's/install -d -o root -g wheel -m 755/install -d -m 755/' -e '/root worker required/d' \
      -e 's/^LOG_MAX=.*/LOG_MAX=$((2 * 1024 * 1024))/' -e 's/^LOG_KEEP=.*/LOG_KEEP=$((1024 * 1024))/' "$SRC" >"$d/helper"
  # 正對照：確認路徑真的換掉了，否則會動到系統的 /var/log
  grep -q "^LOGDIR=$d/logdir\$" "$d/helper" || { echo "副本路徑替換失敗" >&2; exit 1; }
  # 正對照：root 檢查與 chown 都拿掉了（沒拿掉時一般使用者會在檢查處就失敗，測不到 logtrim 本身）
  ! grep -qE 'root worker required|chown root:wheel "\$LOG(DIR|FILE)" &&' "$d/helper" || { echo "副本的 root 檢查或 chown 沒有拿掉" >&2; exit 1; }
  echo "$d"
}
fill() {  # 檔案 bytes：用編號行灌到指定大小
  LC_ALL=C awk -v n="$2" 'BEGIN{i=0; t=0; while (t < n) { s=sprintf("line %08d charon test data abcdefghijklmnopqrstuvwxyz\n", i++); printf "%s", s; t += length(s) } }' >>"$1"
}

# 1. 目錄與檔案都不存在 → 建立
d=$(mk create) || exit 1; out=$(bash "$d/helper" logtrim); rc=$?
[ "$rc" = 0 ] && [ -d "$d/logdir" ] && [ -f "$d/logdir/charon.log" ]; check "不存在時建立目錄與檔案（${out}）" $?
[ "$(stat -f %Lp "$d/logdir/charon.log")" = 644 ] && [ "$(stat -f %Lp "$d/logdir")" = 755 ]; check "權限 644／755" $?

# 2. 灌到 2.5 MB，模擬 charon 以 O_APPEND 開著檔案，截斷後再寫一行
d=$(mk big) || exit 1; mkdir -p "$d/logdir"; F="$d/logdir/charon.log"
fill "$F" $((2500 * 1024))
before=$(stat -f %z "$F"); ino1=$(stat -f %i "$F")
( exec 3>>"$F"; sleep 2; echo "AFTER-TRIM" >&3 ) &
apid=$!
sleep 0.5
bash "$d/helper" logtrim >/dev/null; rc=$?
wait "$apid"
after=$(stat -f %z "$F"); ino2=$(stat -f %i "$F")
real=$(wc -c <"$F" | tr -d ' ')
nul=$(LC_ALL=C tr -cd '\000' <"$F" | wc -c | tr -d ' ')
echo "  截斷前 ${before} bytes → 截斷後 ${after} bytes；inode ${ino1} → ${ino2}；wc -c=${real}；NUL=${nul}"
[ "$rc" = 0 ]; check "logtrim 回傳 0" $?
[ "$after" -gt $((1000 * 1024)) ] && [ "$after" -le $((1024 * 1024 + 100)) ]; check "截成約 1 MB" $?
[ "$ino1" = "$ino2" ]; check "inode 不變" $?
[ "$real" = "$after" ] && [ "$nul" = 0 ]; check "沒有空洞（大小與內容一致、無 NUL）" $?
[ "$(tail -1 "$F")" = "AFTER-TRIM" ]; check "截斷後 O_APPEND 的寫入接在檔尾" $?
head -1 "$F" | grep -qE '^line [0-9]{8} '; check "第一行是完整的一行" $?
[ -z "$(find "$d/logdir" -name '.trim.*')" ]; check "沒有留下 .trim.* 暫存檔" $?

# 3. 未達 2 MB 門檻不動
for kb in 500 1500; do
  d=$(mk "small$kb") || exit 1; mkdir -p "$d/logdir"; F="$d/logdir/charon.log"
  fill "$F" $((kb * 1024)); m1=$(md5 -q "$F")
  bash "$d/helper" logtrim >/dev/null
  [ "$m1" = "$(md5 -q "$F")" ]; check "${kb} KB 內容不變" $?
done

# 3b. 天數保留：最舊一行超過 8 天才重寫，重寫後只留 7 天內
stamp() { date -v-"$1" '+%Y-%m-%d %H:%M:%S'; }
d=$(mk age) || exit 1; mkdir -p "$d/logdir"; F="$d/logdir/charon.log"
{ echo "$(stamp 10d) OLD-10"; echo "  continuation-old"; echo "$(stamp 9d) OLD-9"
  echo "$(stamp 6d) KEEP-6"; echo "  continuation-new"; echo "$(stamp 1H) KEEP-now"; } >"$F"
ino1=$(stat -f %i "$F")
bash "$d/helper" logtrim >/dev/null; rc=$?
got=$(sed -E 's/^[0-9-]+ [0-9:]+ //' "$F" | tr '\n' '|')
[ "$rc" = 0 ] && [ "$got" = "KEEP-6|  continuation-new|KEEP-now|" ]; check "超過 7 天的行與其續行移除（${got}）" $?
[ "$ino1" = "$(stat -f %i "$F")" ]; check "天數截斷 inode 不變" $?
d=$(mk fresh) || exit 1; mkdir -p "$d/logdir"; F="$d/logdir/charon.log"
{ echo "$(stamp 180H) A"; echo "$(stamp 1H) B"; } >"$F"; m1=$(md5 -q "$F")
bash "$d/helper" logtrim >/dev/null
[ "$m1" = "$(md5 -q "$F")" ]; check "最舊 7.5 天：未達 8 天不重寫" $?
d=$(mk allold) || exit 1; mkdir -p "$d/logdir"; F="$d/logdir/charon.log"
{ echo "$(stamp 30d) A"; echo "$(stamp 20d) B"; } >"$F"
bash "$d/helper" logtrim >/dev/null; rc=$?
[ "$rc" = 0 ] && [ ! -s "$F" ]; check "全部過期 → 清空" $?
grep -qE '^LOG_DAYS=7 ' "$SRC" && grep -qF 'LOG_MAX=$((50 * 1024 * 1024))' "$SRC" && grep -qF 'LOG_KEEP=$((40 * 1024 * 1024))' "$SRC"
check "正式值：7 天、上限 50 MB、超過時保留 40 MB" $?

d=$(mk nul) || exit 1; mkdir -p "$d/logdir"; F="$d/logdir/charon.log"
{ printf '\000\000\n'; echo "$(stamp 10d) OLD"; echo "$(stamp 1H) NEW"; } >"$F"
bash "$d/helper" logtrim >/dev/null
[ "$(wc -l <"$F" | tr -d ' ')" = 1 ] && [ "$(stat -f %Lp "$d/logdir/.lock-trim")" = 600 ]; check "檔內有 NUL 仍照天數清理；鎖檔 600" $?

# 3c. 鎖、中斷與失敗
d=$(mk lock) || exit 1; mkdir -p "$d/logdir"; F="$d/logdir/charon.log"
fill "$F" $((2500 * 1024)); m1=$(md5 -q "$F")
/usr/bin/perl -MFcntl=:flock -e 'open(my $f, ">>", $ARGV[0]) or die; flock($f, LOCK_EX) or die; sleep 20' "$d/logdir/.lock-trim" & holder=$!
sleep 0.5
out=$(bash "$d/helper" logtrim); rc=$?
[ "$rc" = 0 ] && [ "$out" = "ok logtrim busy" ] && [ "$(md5 -q "$F")" = "$m1" ]; check "另一個清理進行中 → 略過、內容不變（${out}）" $?
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
: >"$d/logdir/.trim.stale"
bash "$d/helper" logtrim >/dev/null; rc=$?
[ "$rc" = 0 ] && [ "$(stat -f %z "$F")" -le $((1024 * 1024 + 100)) ]; check "持有者結束後鎖自動釋放" $?
[ ! -e "$d/logdir/.trim.stale" ] && [ ! -e "$d/logdir/charon.log.bak" ]; check "清掉上次殘留的暫存檔，成功後不留備份" $?
d=$(mk term) || exit 1; mkdir -p "$d/logdir"; F="$d/logdir/charon.log"
fill "$F" $((2500 * 1024))
sed -i '' 's/cat "\$bak" >>"\$LOGFILE"/{ sleep 2; cat "$bak" >>"$LOGFILE"; }/' "$d/helper"
grep -qF '{ sleep 2; cat "$bak"' "$d/helper" || { echo "中斷情境替換失敗"; exit 1; }
bash "$d/helper" logtrim >/dev/null 2>&1 & worker=$!
for _ in $(seq 1 50); do [ -e "$d/logdir/charon.log.bak" ] && [ ! -s "$F" ] && break; sleep 0.1; done
[ ! -s "$F" ]; check "正對照：已清空、尚未寫回" $?
kill -TERM "$worker" 2>/dev/null; wait "$worker" 2>/dev/null
[ "$(stat -f %z "$F")" -gt $((1000 * 1024)) ]; check "寫回期間收到 TERM → 仍寫完" $?
d=$(mk failfilter) || exit 1; mkdir -p "$d/logdir"; F="$d/logdir/charon.log"
fill "$F" $((2500 * 1024)); m1=$(md5 -q "$F")
sed -i '' 's/LC_ALL=C awk -v c=/LC_ALL=C false -v c=/' "$d/helper"
grep -q 'LC_ALL=C false -v c=' "$d/helper" || { echo "失敗情境替換失敗"; exit 1; }
out=$(bash "$d/helper" logtrim); rc=$?
[ "$rc" != 0 ] && [ "${out#fail logtrim}" != "$out" ] && [ "$(md5 -q "$F")" = "$m1" ] && [ -z "$(find "$d/logdir" -name '.trim.*')" ]; check "整理失敗 → 回報 fail、紀錄不變、不留暫存檔" $?

# 4. log 檔是 symlink → 拒絕，目標不受影響
d=$(mk symfile) || exit 1; mkdir -p "$d/logdir"; T="$d/target.txt"
fill "$T" $((2500 * 1024)); m1=$(md5 -q "$T"); chmod 600 "$T"
ln -s "$T" "$d/logdir/charon.log"
bash "$d/helper" logtrim >/dev/null; rc=$?
[ "$rc" != 0 ] && [ "$(md5 -q "$T")" = "$m1" ] && [ "$(stat -f %Lp "$T")" = 600 ]; check "log 檔為 symlink → 拒絕，目標內容與權限不變" $?

# 5. log 目錄是 symlink → 拒絕
d=$(mk symdir) || exit 1; mkdir -p "$d/realdir"; ln -s "$d/realdir" "$d/logdir"
bash "$d/helper" logtrim >/dev/null; rc=$?
[ "$rc" != 0 ] && [ ! -e "$d/realdir/charon.log" ]; check "log 目錄為 symlink → 拒絕、沒有建檔" $?

# 6. hard link → 拒絕
d=$(mk hard) || exit 1; mkdir -p "$d/logdir"; T="$d/other.txt"
fill "$T" $((2500 * 1024)); m1=$(md5 -q "$T")
ln "$T" "$d/logdir/charon.log"
bash "$d/helper" logtrim >/dev/null; rc=$?
[ "$rc" != 0 ] && [ "$(md5 -q "$T")" = "$m1" ]; check "log 檔有多個 hard link → 拒絕，內容不變" $?

# 7. 參數與白名單：worker 本身
d=$(mk args) || exit 1; bash "$d/helper" logtrim /etc/passwd >/dev/null 2>&1; rc=$?
[ "$rc" = 2 ] && [ ! -e "$d/logdir" ]; check "worker：logtrim 帶參數 → exit 2、不動作" $?
bash "$d/helper" bogus >/dev/null 2>&1; rc=$?
[ "$rc" = 2 ]; check "worker：未知子命令仍拒絕" $?

# 8. 包裝程式（App 實際呼叫的入口）：在交給 worker 之前就拒絕
bash "$WRAPPER" logtrim /etc/passwd >/dev/null 2>&1; rc=$?
[ "$rc" = 2 ]; check "包裝程式：logtrim 帶參數 → exit 2（實際 ${rc}）" $?
bash "$WRAPPER" bogus >/dev/null 2>&1; rc=$?
[ "$rc" = 2 ]; check "包裝程式：未知子命令 → exit 2（實際 ${rc}）" $?
grep -qE '^[[:space:]]*status\|sas\|logtrim\)' "$WRAPPER" && grep -q 'exec "\$WORKER" "\$1"' "$WRAPPER"
check "包裝程式把 logtrim 交給 worker（測 worker 副本才有意義，正對照）" $?

echo "通過 ${pass}，失敗 ${fail}"
[ "$fail" = 0 ]
