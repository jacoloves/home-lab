#!/usr/bin/env bats
# backup-sealed-secrets-keys.sh のテスト。
# kubectl と age をスタブに差し替え、「何本の鍵を退避したか」「世代管理」「メトリクス出力」を検証する。

setup() {
  SCRIPT="${BATS_TEST_DIRNAME}/../ansible/roles/monitoring/files/backup-sealed-secrets-keys.sh"
  TMP="$(mktemp -d)"
  export BACKUP_DIR="${TMP}/rescue"
  export TEXTFILE_DIR="${TMP}/textfile"
  export AGE_RECIPIENTS_FILE="${TMP}/recipients.txt"
  echo "age1dummyrecipient" > "$AGE_RECIPIENTS_FILE"
  mkdir -p "$BACKUP_DIR" "$TEXTFILE_DIR"

  # 鍵の本数はテストごとに STUB_KEYS で変える
  export STUB_KEYS=3
  cat > "${TMP}/kubectl" <<'EOF'
#!/usr/bin/env bash
echo "apiVersion: v1"
echo "items:"
for i in $(seq 1 "$STUB_KEYS"); do
  echo "- metadata:"
  echo "    name: sealed-secrets-key$i"
done
EOF
  # age のスタブ: 入力をそのまま出力ファイルに書く(-o の次の引数が出力先)
  cat > "${TMP}/age" <<'EOF'
#!/usr/bin/env bash
out=""
while [ $# -gt 0 ]; do
  case "$1" in -o) out="$2"; shift 2 ;; *) shift ;; esac
done
cat > "$out"
EOF
  chmod +x "${TMP}/kubectl" "${TMP}/age"
  export KUBECTL="${TMP}/kubectl"
  export AGE="${TMP}/age"
}

teardown() {
  rm -rf "$TMP"
}

@test "全部の鍵を暗号化して日付付きファイルに保存する" {
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  f="$(ls "$BACKUP_DIR"/sealed-secrets-keys-*.age)"
  [ "$(grep -c 'name: sealed-secrets-key' "$f")" -eq 3 ]
}

@test "成功時刻と鍵の本数をメトリクスに書く" {
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -q '^sealed_secrets_key_backup_last_success_timestamp_seconds [0-9]\+$' "$TEXTFILE_DIR/sealed_secrets_key_backup.prom"
  grep -q '^sealed_secrets_key_backup_keys 3$' "$TEXTFILE_DIR/sealed_secrets_key_backup.prom"
}

@test "鍵が0本なら失敗し、ファイルもメトリクスも更新しない" {
  export STUB_KEYS=0
  run "$SCRIPT"
  [ "$status" -ne 0 ]
  [ -z "$(ls "$BACKUP_DIR")" ]
  [ ! -e "$TEXTFILE_DIR/sealed_secrets_key_backup.prom" ]
}

@test "受信者ファイルが無ければ失敗する" {
  rm "$AGE_RECIPIENTS_FILE"
  run "$SCRIPT"
  [ "$status" -ne 0 ]
}

@test "KEEP 世代を超えた古いファイルを消す" {
  export KEEP=2
  for d in 20260101 20260108 20260115; do
    touch "$BACKUP_DIR/sealed-secrets-keys-$d.age"
  done
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(ls "$BACKUP_DIR"/sealed-secrets-keys-*.age | wc -l)" -eq 2 ]
  [ ! -e "$BACKUP_DIR/sealed-secrets-keys-20260101.age" ]
}

@test "手で作った旧形式のファイル(sealed-secrets-key.age)は消さない" {
  export KEEP=1
  touch "$BACKUP_DIR/sealed-secrets-key.age"
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [ -e "$BACKUP_DIR/sealed-secrets-key.age" ]
}
