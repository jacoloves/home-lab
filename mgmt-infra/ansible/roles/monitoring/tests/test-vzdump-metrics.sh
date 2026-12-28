#!/usr/bin/env bash
# vzdump-metrics.sh.j2 のうち、保護付きバックアップの集計を検証する。
# 一時ディレクトリだけを使い、実際のバックアップには触れない。
set -euo pipefail

role_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
dump="$work/dump"
mkdir "$dump" "$work/out"

ansible localhost -i localhost, -c local -m ansible.builtin.template \
  -a "src=$role_dir/templates/vzdump-metrics.sh.j2 dest=$work/run.sh mode=0755" \
  -e ansible_become=false \
  -e ansible_python_interpreter=/usr/bin/python3 \
  -e "node_exporter_textfile_dir=$work/out" \
  -e "vzdump_backup_dir=$dump" \
  -e '{"vzdump_watch_vmids": [201]}'

failed=0
assert_line() {
  if grep -Fxq -- "$1" "$work/out/vzdump.prom"; then
    echo "OK: $1"
  else
    echo "NG: $1"
    failed=1
  fi
}

echo "== 保護付きだけを集計する(無圧縮も対象、本体の無い .protected は無視)"
printf 'aaaa' > "$dump/vzdump-qemu-201-a.vma"
printf 'bbb' > "$dump/vzdump-qemu-211-b.vma.zst"
printf 'cc' > "$dump/vzdump-qemu-212-c.vma.zst"
touch -d @1000 "$dump/vzdump-qemu-201-a.vma"
touch -d @2000 "$dump/vzdump-qemu-211-b.vma.zst"
touch -d @500 "$dump/vzdump-qemu-212-c.vma.zst"
touch "$dump/vzdump-qemu-201-a.vma.protected" \
  "$dump/vzdump-qemu-211-b.vma.zst.protected" \
  "$dump/vzdump-qemu-999-orphan.vma.zst.protected"
"$work/run.sh"
assert_line 'vzdump_protected_backups 2'
assert_line 'vzdump_protected_backup_bytes 7'
assert_line 'vzdump_protected_backup_oldest_timestamp_seconds 1000'

echo "== 保護付きが無ければ 0 を出す"
rm "$dump"/*.protected
"$work/run.sh"
assert_line 'vzdump_protected_backups 0'
assert_line 'vzdump_protected_backup_bytes 0'
assert_line 'vzdump_protected_backup_oldest_timestamp_seconds 0'

exit "$failed"
