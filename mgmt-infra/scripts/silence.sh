#!/usr/bin/env bash
# k8s の保守作業中に Alertmanager のサイレンスを入れる・外すためのスクリプト。
#
# 使い方:
#   silence.sh start [-d 期間] [-c コメント]   サイレンスを入れる(既定 2h)
#   silence.sh status                          有効なサイレンスと記録中の ID を表示する
#   silence.sh stop                            start で入れたサイレンスをすべて解除する
#
# なぜ ID をファイルに記録するのか:
#   amtool は作成したサイレンスの ID しか返さず、コメントで検索する手段も無い。
#   毎回 ID を手でコピーして expire するのが面倒なので、start で記録し stop でまとめて消す。
#
# 環境変数(通常は設定不要):
#   SILENCE_MATCHER     対象アラートの matcher
#   SILENCE_STATE_FILE  ID を記録するファイル
#   MONITORING_DIR      Alertmanager の docker compose があるディレクトリ
#   SILENCE_AMTOOL      amtool の呼び出し方を差し替える(テスト用)

set -euo pipefail

readonly DEFAULT_MATCHER='alertname=~"Kube.*|HostDown|ExporterDown|ServiceDown"'
readonly DEFAULT_DURATION='2h'

MATCHER="${SILENCE_MATCHER:-$DEFAULT_MATCHER}"
STATE_FILE="${SILENCE_STATE_FILE:-$HOME/.local/state/homelab/silence-ids}"
# スクリプトは mgmt-infra/scripts/ に置く前提。compose はその隣の compose/monitoring
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MONITORING_DIR="${MONITORING_DIR:-$SCRIPT_DIR/../compose/monitoring}"

usage() {
  cat >&2 <<EOF
使い方:
  $(basename "$0") start [-d 期間] [-c コメント]   サイレンスを入れる(既定 ${DEFAULT_DURATION})
  $(basename "$0") status                          有効なサイレンスと記録中の ID を表示する
  $(basename "$0") stop                            start で入れたサイレンスをすべて解除する

期間の例: 30m / 2h / 1h30m
EOF
}

# amtool を実行する。
# Alertmanager コンテナ内の amtool を使うので、mgmt host に amtool を入れなくてよい。
# -T は出力を変数で受け取るため(TTY を割り当てると改行コードが混ざる)。
amtool() {
  if [[ -n "${SILENCE_AMTOOL:-}" ]]; then
    "$SILENCE_AMTOOL" "$@"
  else
    docker compose --project-directory "$MONITORING_DIR" exec -T alertmanager \
      amtool --alertmanager.url=http://localhost:9093 "$@"
  fi
}

cmd_start() {
  local duration="$DEFAULT_DURATION"
  local comment="maintenance (by ${USER:-unknown})"
  local opt
  OPTIND=1
  while getopts ':d:c:' opt; do
    case "$opt" in
      d) duration="$OPTARG" ;;
      c) comment="$OPTARG" ;;
      *) usage; exit 2 ;;
    esac
  done

  # amtool に渡す前に弾く。誤った値で長時間のサイレンスが入る事故を避けるため
  if [[ ! "$duration" =~ ^([0-9]+[smhd])+$ ]]; then
    echo "エラー: 期間の形式が不正です: ${duration}(例: 30m, 2h, 1h30m)" >&2
    exit 1
  fi

  local id
  id="$(amtool silence add "$MATCHER" --duration="$duration" --comment="$comment")"
  if [[ -z "$id" ]]; then
    echo "エラー: サイレンスの ID を取得できませんでした" >&2
    exit 1
  fi

  mkdir -p "$(dirname "$STATE_FILE")"
  echo "$id" >> "$STATE_FILE"
  echo "サイレンスを入れました: ${id}(期間 ${duration}、コメント: ${comment})"
}

cmd_status() {
  echo "== 有効なサイレンス"
  amtool silence query
  echo
  echo "== このスクリプトで記録中の ID(${STATE_FILE})"
  if [[ -s "$STATE_FILE" ]]; then
    cat "$STATE_FILE"
  else
    echo "(なし)"
  fi
}

cmd_stop() {
  if [[ ! -s "$STATE_FILE" ]]; then
    echo "解除するサイレンスはありません"
    return 0
  fi

  local id failed=0
  while IFS= read -r id; do
    [[ -z "$id" ]] && continue
    # 期限切れや手動で解除済みの ID は失敗するが、残りの解除は続ける
    if amtool silence expire "$id"; then
      echo "解除しました: ${id}"
    else
      echo "警告: 解除に失敗しました(期限切れの可能性): ${id}" >&2
      failed=1
    fi
  done < "$STATE_FILE"

  # 失敗した ID も残さない。残すと次回の stop で毎回警告が出るため
  : > "$STATE_FILE"
  return "$failed"
}

main() {
  local sub="${1:-}"
  [[ $# -gt 0 ]] && shift
  case "$sub" in
    start)  cmd_start "$@" ;;
    status) cmd_status ;;
    stop)   cmd_stop ;;
    *)      usage; exit 2 ;;
  esac
}

main "$@"
