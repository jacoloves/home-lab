#!/usr/bin/env bash
# Sealed Secrets の秘密鍵をすべて age で暗号化して退避する。systemd timer から週1回実行する。
#
# なぜ必要か:
#   controller は約30日ごとに新しい鍵を作り、以降の kubeseal はその鍵で暗号化する。
#   構築時の鍵だけを退避していると、クラスタ再構築時に新しい SealedSecret を復号できない。
#   鍵の更新(ローテーション)は残したまま、退避を自動化することで両立させる。
#
# なぜ公開鍵(受信者)で暗号化するのか:
#   無人で動くスクリプトに復号用の identity を持たせないため。
#   復号確認は人が identity を使って行う(定期的な復元テストで実施)。
#
# 環境変数:
#   AGE_RECIPIENTS_FILE  age の公開鍵ファイル(age-keygen -y ~/rescue-identity.txt で作る)
#   BACKUP_DIR           保存先(既定 ~/rescue)
#   KEEP                 残す世代数(既定 8 = 約2か月分)
#   TEXTFILE_DIR         node_exporter の textfile コレクタのディレクトリ(空ならメトリクスを書かない)
#   KUBECTL / AGE        コマンドの差し替え(テスト用)

set -euo pipefail

AGE_RECIPIENTS_FILE="${AGE_RECIPIENTS_FILE:-$HOME/rescue/age-recipients.txt}"
BACKUP_DIR="${BACKUP_DIR:-$HOME/rescue}"
KEEP="${KEEP:-8}"
TEXTFILE_DIR="${TEXTFILE_DIR:-}"
KUBECTL="${KUBECTL:-kubectl}"
AGE="${AGE:-age}"

readonly NAMESPACE="kube-system"
readonly LABEL="sealedsecrets.bitnami.com/sealed-secrets-key"
readonly PREFIX="sealed-secrets-keys-"

die() {
  echo "エラー: $*" >&2
  exit 1
}

[[ -f "$AGE_RECIPIENTS_FILE" ]] || die "受信者ファイルがありません: ${AGE_RECIPIENTS_FILE}"
mkdir -p "$BACKUP_DIR"

# 一時ファイルは保存先と同じディレクトリに作る。mv を同一ファイルシステム内の置き換えにし、
# 途中で失敗しても壊れたファイルが正式な名前で残らないようにするため。
tmp="$(mktemp "${BACKUP_DIR}/.${PREFIX}XXXXXX")"
trap 'rm -f "$tmp"' EXIT

keys_yaml="$("$KUBECTL" -n "$NAMESPACE" get secret -l "$LABEL" -o yaml)"
count="$(grep -c 'name: sealed-secrets-key' <<<"$keys_yaml" || true)"
# 0本は「権限不足」や「接続先の誤り」の兆候。空のバックアップで正常扱いにしない
[[ "$count" -gt 0 ]] || die "鍵が1本も取得できませんでした(kubeconfig と権限を確認)"

"$AGE" -e -R "$AGE_RECIPIENTS_FILE" -o "$tmp" <<<"$keys_yaml"
[[ -s "$tmp" ]] || die "暗号化したファイルが空です"

out="${BACKUP_DIR}/${PREFIX}$(date +%Y%m%d).age"
mv "$tmp" "$out"
chmod 600 "$out"
trap - EXIT
echo "退避しました: ${out}(鍵 ${count} 本)"

# 世代管理。このスクリプトが作った形式のファイルだけを対象にし、手で作ったものは消さない。
# ファイル名の日付で並べる(mtime はコピーや復元で変わりうるため使わない)
shopt -s nullglob
generations=("$BACKUP_DIR"/"$PREFIX"*.age)
shopt -u nullglob
mapfile -t old < <(printf '%s\n' "${generations[@]}" | sort -r | tail -n +"$((KEEP + 1))")
if [[ ${#old[@]} -gt 0 ]]; then
  rm -f -- "${old[@]}"
  echo "古い世代を削除しました: ${#old[@]} 件"
fi

# 監視用のメトリクス。vzdump の鮮度と同じく textfile コレクタ経由で Prometheus に渡す
if [[ -n "$TEXTFILE_DIR" ]]; then
  prom="${TEXTFILE_DIR}/sealed_secrets_key_backup.prom"
  cat > "${prom}.tmp" <<EOF
# HELP sealed_secrets_key_backup_last_success_timestamp_seconds Sealed Secrets の鍵を最後に退避できた時刻
# TYPE sealed_secrets_key_backup_last_success_timestamp_seconds gauge
sealed_secrets_key_backup_last_success_timestamp_seconds $(date +%s)
# HELP sealed_secrets_key_backup_keys 最後に退避した鍵の本数
# TYPE sealed_secrets_key_backup_keys gauge
sealed_secrets_key_backup_keys ${count}
EOF
  mv "${prom}.tmp" "$prom"
fi
