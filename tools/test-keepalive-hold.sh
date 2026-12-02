#!/bin/bash
# 輔助程式 up／down 調整 net.necp.pass_keepalives 的副本測試（#37）：一般使用者權限即可，不需要 sudo。
#   bash tools/test-keepalive-hold.sh
# 把 splitswan-helper 複製一份，sysctl 換成讀寫暫存檔的假指令、route-helper 換成只記錄參數的假程式、
# 標記目錄換成暫存目錄。不碰真的 sysctl，也不連 VPN。設 KEEP_TMP=1 可保留暫存目錄方便檢查。
set -uo pipefail
SRC="$(cd "$(dirname "$0")/.." && pwd)/splitswan-helper"
[ -f "$SRC" ] || { echo "找不到 $SRC"; exit 1; }
RUN=$(mktemp -d "${TMPDIR:-/tmp}/splitswan-keepalive.XXXXXX") || exit 1
if [ "${KEEP_TMP:-0}" = 1 ]; then echo "暫存目錄保留在 $RUN"; else trap 'command rm -r "$RUN"' EXIT; fi

pass=0; fail=0
check() { if [ "$2" = 0 ]; then echo "✅ $1"; pass=$((pass+1)); else echo "❌ $1"; fail=$((fail+1)); fi; }

mk() {  # 情境名 [初始值|missing] → 建立 helper 副本與假指令，印出情境目錄
  local d="$RUN/$1"; mkdir -p "$d/bin"
  if [ "${2:-1}" = missing ]; then : >"$d/missing"; else echo "${2:-1}" >"$d/value"; fi
  echo "{ sec = 1700000000, usec = 0 } Mon Nov 14 00:00:00 2023" >"$d/boottime"
  cat >"$d/bin/sysctl" <<EOF
#!/bin/bash
[ -f "$d/missing" ] && exit 1
case "\$1" in
  -n) case "\$2" in
        net.necp.pass_keepalives) cat "$d/value" ;;
        kern.boottime) cat "$d/boottime" ;;
        *) exit 1 ;;
      esac ;;
  -w) [ -f "$d/wfail" ] && exit 1
      [ "\${2%%=*}" = net.necp.pass_keepalives ] && echo "\${2#*=}" >|"$d/value" && echo "\$2" >>"$d/writes" ;;
esac
EOF
  cat >"$d/root" <<EOF
#!/bin/bash
echo "\$*" >>"$d/calls"
if [ -n "\${FAKE_ROOT_SLEEP:-}" ]; then
  trap 'echo got-term >>"$d/calls"; exit 7' TERM
  sleep "\$FAKE_ROOT_SLEEP" & wait
fi
exit \${FAKE_ROOT_RC:-0}
EOF
  chmod +x "$d/bin/sysctl" "$d/root"
  sed -e "s#^PATH=.*#PATH=$d/bin:/usr/bin:/bin:/usr/sbin:/sbin#" \
      -e "s#^ROOT=.*#ROOT=$d/root#" \
      -e "s#^NECP_DIR=.*#NECP_DIR=$d/necp#" "$SRC" >"$d/helper"
  # 正對照：路徑真的換掉了，否則會動到系統的 sysctl 與 /var/run
  grep -q "^NECP_DIR=$d/necp\$" "$d/helper" && grep -q "^ROOT=$d/root\$" "$d/helper" \
    && grep -q "^PATH=$d/bin:" "$d/helper" || { echo "副本路徑替換失敗" >&2; exit 1; }
  echo "$d"
}
val() { cat "$1/value"; }
marker() { [ -f "$1/necp/pass-keepalives" ]; }

# 1. 預設值 1：up 改成 0 並留標記，照常轉給 route-helper
d=$(mk normal 1) || exit 1
bash "$d/helper" up 2 rev7; rc=$?
[ "$rc" = 0 ] && [ "$(val "$d")" = 0 ] && marker "$d"; check "up：1 → 0 並留標記" $?
[ "$(tail -1 "$d/calls")" = "company-up 2 rev7" ]; check "up：照常轉給 route-helper（參數不變）" $?
[ "$(stat -f %Lp "$d/necp")" = 700 ]; check "標記目錄權限 700" $?

# 2. 再 up 一次：值與標記不變，不重複寫入
bash "$d/helper" up >/dev/null
[ "$(val "$d")" = 0 ] && marker "$d" && [ "$(wc -l <"$d/writes" | tr -d ' ')" = 1 ]; check "重複 up：不再寫入" $?

# 3. down：先斷線再還原成 1、移除標記
bash "$d/helper" down; rc=$?
[ "$rc" = 0 ] && [ "$(val "$d")" = 1 ] && ! marker "$d"; check "down：還原成 1 並移除標記" $?
[ "$(tail -1 "$d/calls")" = "company-down" ]; check "down：照常轉給 route-helper" $?

# 4. 再 down 一次：沒有標記就不動
bash "$d/helper" down
[ "$(val "$d")" = 1 ] && [ "$(wc -l <"$d/writes" | tr -d ' ')" = 2 ]; check "重複 down：不再寫入" $?

# 5. route-helper 斷線失敗：結束代碼照傳，仍然還原
d=$(mk downfail 1) || exit 1; bash "$d/helper" up >/dev/null
FAKE_ROOT_RC=3 bash "$d/helper" down; rc=$?
[ "$rc" = 3 ] && [ "$(val "$d")" = 1 ] && ! marker "$d"; check "down 失敗：代碼照傳（${rc}）且仍還原" $?

# 6. 使用者自己設成 0：up 不留標記，down 不改回 1
d=$(mk userzero 0) || exit 1
bash "$d/helper" up >/dev/null; bash "$d/helper" down
[ "$(val "$d")" = 0 ] && ! marker "$d" && [ ! -f "$d/writes" ]; check "使用者設定的 0：up／down 都不動" $?

# 7. 這個 macOS 沒有這個 sysctl：照常連線
d=$(mk missing missing) || exit 1
bash "$d/helper" up; rc=$?
[ "$rc" = 0 ] && [ "$(tail -1 "$d/calls")" = "company-up auto " ] && ! marker "$d"; check "沒有 sysctl：照常連線、不留標記" $?

# 8. 標記目錄是 symlink：不寫入、不跟隨
d=$(mk symlink 1) || exit 1; mkdir "$d/elsewhere"; ln -s "$d/elsewhere" "$d/necp"
bash "$d/helper" up >/dev/null
[ "$(val "$d")" = 1 ] && [ ! -f "$d/elsewhere/pass-keepalives" ]; check "標記目錄是 symlink：不動" $?

# 9. 標記還在但值已被改回 1：只清標記
d=$(mk stale 1) || exit 1; mkdir -m 700 "$d/necp"; cp "$d/boottime" "$d/necp/pass-keepalives"
bash "$d/helper" down
[ "$(val "$d")" = 1 ] && ! marker "$d" && [ ! -f "$d/writes" ]; check "殘留標記、值已是 1：只清標記、不寫入" $?

# 9b. 重開機前留下的標記（開機時間不同），之後使用者自己設成 0：down 不改回 1
d=$(mk reboot 0) || exit 1; mkdir -m 700 "$d/necp"; echo "{ sec = 1600000000, usec = 0 } old" >"$d/necp/pass-keepalives"
bash "$d/helper" down
[ "$(val "$d")" = 0 ] && ! marker "$d" && [ ! -f "$d/writes" ]; check "重開機前的標記：不動使用者的 0，只清標記" $?

# 9c. 標記內容是本次開機時間
d=$(mk boottime 1) || exit 1; bash "$d/helper" up >/dev/null
cmp -s "$d/boottime" "$d/necp/pass-keepalives"; check "標記內容是開機時間" $?

# 11. up 失敗：結束代碼照傳，並還原成 1
d=$(mk upfail 1) || exit 1
FAKE_ROOT_RC=1 bash "$d/helper" up 3; rc=$?
[ "$rc" = 1 ] && [ "$(val "$d")" = 1 ] && ! marker "$d"; check "up 失敗：代碼照傳（${rc}）且還原成 1" $?

# 12. down 執行中收到 TERM：轉給 route-helper，等它結束後才還原，代碼照傳
d=$(mk term 1) || exit 1; bash "$d/helper" up >/dev/null
FAKE_ROOT_SLEEP=20 bash "$d/helper" down & hp=$!
for _ in $(seq 1 50); do grep -q company-down "$d/calls" 2>/dev/null && break; sleep 0.1; done
kill -TERM "$hp"; wait "$hp"; rc=$?
grep -q got-term "$d/calls" && [ "$rc" = 7 ] && [ "$(val "$d")" = 1 ] && ! marker "$d"
check "down 收到 TERM：轉給子程序（代碼 ${rc}）並還原" $?
pgrep -f "$d/root" >/dev/null; [ $? = 1 ]; check "down 收到 TERM：沒有留下孤兒程序" $?

# 13. sysctl 寫入失敗：照常連線，不留會誤導還原的狀態
d=$(mk wfail 1) || exit 1; : >"$d/wfail"
bash "$d/helper" up; rc=$?
[ "$rc" = 0 ] && [ "$(val "$d")" = 1 ] && [ "$(tail -1 "$d/calls")" = "company-up auto " ]; check "sysctl 寫入失敗：照常連線" $?
rm -f "$d/wfail"; bash "$d/helper" down
[ "$(val "$d")" = 1 ]; check "sysctl 寫入失敗後 down：值維持 1" $?

# 14. 還原時標記目錄已被換成 symlink：不跟隨
d=$(mk swap 1) || exit 1; bash "$d/helper" up >/dev/null
mv "$d/necp" "$d/real"; mkdir "$d/elsewhere"; cp "$d/boottime" "$d/elsewhere/pass-keepalives"; ln -s "$d/elsewhere" "$d/necp"
bash "$d/helper" down
[ -f "$d/elsewhere/pass-keepalives" ] && [ "$(val "$d")" = 0 ]; check "還原時目錄是 symlink：不跟隨、不刪檔" $?

# 10. 參數錯誤仍然拒絕，且不動設定
d=$(mk badarg 1) || exit 1
bash "$d/helper" up 4 2>/dev/null; rc=$?
[ "$rc" = 2 ] && [ "$(val "$d")" = 1 ] && [ ! -f "$d/calls" ]; check "up 參數錯誤：拒絕且不動設定" $?
bash "$d/helper" down extra 2>/dev/null; rc=$?
[ "$rc" = 2 ] && [ ! -f "$d/calls" ]; check "down 多帶參數：拒絕" $?

echo "通過 ${pass}，失敗 ${fail}"
[ "$fail" = 0 ]
