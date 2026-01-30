#!/bin/bash

# Copilot Chat 会话管理脚本
# 用法: 
#   导入会话: ./manage-copilot-sessions.sh <会话JSON文件路径>
#   重建索引: ./manage-copilot-sessions.sh

set -e

# 颜色定义
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# 查找工作区存储路径
if [ -d "$HOME/Library/Application Support/Code/User/workspaceStorage" ]; then
    VSCODE_STORAGE="$HOME/Library/Application Support/Code/User/workspaceStorage"
elif [ -d "$HOME/.config/Code/User/workspaceStorage" ]; then
    VSCODE_STORAGE="$HOME/.config/Code/User/workspaceStorage"
else
    echo -e "${RED}错误: 找不到VS Code工作区存储目录${NC}"
    exit 1
fi

# 选择工作区的通用函数
select_workspace() {
    local show_session_hint="$1"
    
    echo "可用的工作区列表："
    echo "===================="
    WORKSPACE_LIST=()
    COUNTER=1
    for workspace_dir in "$VSCODE_STORAGE"/*; do
        if [ -d "$workspace_dir" ]; then
            WS_ID=$(basename "$workspace_dir")
            STATE_DB="$workspace_dir/state.vscdb"
            
            # 尝试读取工作区打开的文件夹
            FOLDER_INFO=""
            if [ -f "$workspace_dir/workspace.json" ]; then
                FOLDER_PATH=$(jq -r '.folder // ""' "$workspace_dir/workspace.json" 2>/dev/null | sed 's|^file://||' | python3 -c "import sys; from urllib.parse import unquote; print(unquote(sys.stdin.read().strip()))" 2>/dev/null)
                if [ -n "$FOLDER_PATH" ]; then
                    FOLDER_NAME=$(basename "$FOLDER_PATH")
                    FOLDER_INFO=" -> $FOLDER_NAME"
                fi
            fi
            
            # 检查是否有会话
            SESSION_COUNT=0
            if [ -d "$workspace_dir/chatSessions" ]; then
                SESSION_COUNT=$(ls -1 "$workspace_dir/chatSessions"/*.json 2>/dev/null | wc -l | tr -d ' ')
            fi
            
            # 标记源工作区
            MARKER=""
            if [ -n "$SOURCE_WORKSPACE_ID" ] && [ "$WS_ID" = "$SOURCE_WORKSPACE_ID" ]; then
                MARKER=" ${YELLOW}[来源]${NC}"
            fi
            
            if [ "$show_session_hint" = "true" ]; then
                echo -e "$COUNTER) $WS_ID$FOLDER_INFO (会话数: $SESSION_COUNT)$MARKER"
            else
                echo -e "$COUNTER) $WS_ID$FOLDER_INFO (会话文件数: $SESSION_COUNT)"
            fi
            WORKSPACE_LIST+=("$WS_ID")
            ((COUNTER++))
        fi
    done

    echo ""
    echo "请选择工作区（输入序号或完整工作区ID）："
    read -p "选择: " USER_INPUT

    # 判断输入是序号还是ID
    if [[ "$USER_INPUT" =~ ^[0-9]+$ ]]; then
        # 输入的是序号
        INDEX=$((USER_INPUT - 1))
        if [ $INDEX -ge 0 ] && [ $INDEX -lt ${#WORKSPACE_LIST[@]} ]; then
            WORKSPACE_ID="${WORKSPACE_LIST[$INDEX]}"
            CURRENT_WORKSPACE="$VSCODE_STORAGE/$WORKSPACE_ID"
        else
            echo -e "${RED}错误: 无效的序号${NC}"
            exit 1
        fi
    else
        # 输入的是工作区ID
        WORKSPACE_ID="$USER_INPUT"
        CURRENT_WORKSPACE="$VSCODE_STORAGE/$WORKSPACE_ID"
    fi

    echo -e "${GREEN}已选择工作区: $WORKSPACE_ID${NC}"
    
    # 重要提示
    echo ""
    echo -e "${YELLOW}⚠ 重要: 为确保操作成功，请在运行此脚本前关闭所有VS Code窗口${NC}"
    echo -e "${YELLOW}   (VS Code运行时会在关闭时覆盖数据库，导致操作失败)${NC}"
    echo ""
    read -p "按Enter继续，或Ctrl+C取消..." _
}

# 重建索引函数
rebuild_index() {
    echo -e "${YELLOW}=== Copilot Chat 会话索引重建工具 ===${NC}"
    echo "此工具将扫描所有会话文件并重建索引"
    echo ""
    
    select_workspace "false"
    
    STATE_DB="$CURRENT_WORKSPACE/state.vscdb"
    CHAT_SESSIONS_DIR="$CURRENT_WORKSPACE/chatSessions"

    if [ ! -f "$STATE_DB" ]; then
        echo -e "${RED}错误: 工作区状态数据库不存在: $STATE_DB${NC}"
        exit 1
    fi

    if [ ! -d "$CHAT_SESSIONS_DIR" ]; then
        echo -e "${RED}错误: chatSessions目录不存在: $CHAT_SESSIONS_DIR${NC}"
        exit 1
    fi

    # 备份数据库
    BACKUP_FILE="$STATE_DB.backup.$(date +%Y%m%d_%H%M%S)"
    cp "$STATE_DB" "$BACKUP_FILE"
    echo -e "${GREEN}✓ 数据库已备份: $BACKUP_FILE${NC}"

    # 读取当前索引
    CURRENT_INDEX=$(sqlite3 "$STATE_DB" "SELECT value FROM ItemTable WHERE key = 'chat.ChatSessionStore.index'" 2>/dev/null)

    if [ -z "$CURRENT_INDEX" ] || [ "$CURRENT_INDEX" = "null" ]; then
        echo -e "${YELLOW}⚠ 未找到现有索引，将创建新索引${NC}"
        CURRENT_INDEX='{"version":1,"entries":{}}'
    fi

    echo ""
    echo -e "${BLUE}扫描会话文件...${NC}"

    # 扫描所有会话文件
    TOTAL_FILES=0
    MISSING_IN_INDEX=0
    ADDED_COUNT=0

    for session_file in "$CHAT_SESSIONS_DIR"/*.json; do
        if [ ! -f "$session_file" ]; then
            continue
        fi
        
        ((TOTAL_FILES++))
        
        SESSION_ID=$(basename "$session_file" .json)
        
        # 检查是否在索引中
        IN_INDEX=$(echo "$CURRENT_INDEX" | jq -e ".entries.\"$SESSION_ID\"" > /dev/null 2>&1 && echo "true" || echo "false")
        
        if [ "$IN_INDEX" = "false" ]; then
            ((MISSING_IN_INDEX++))
            
            # 从文件中读取信息
            SESSION_DATA=$(cat "$session_file")
            
            TITLE=$(echo "$SESSION_DATA" | jq -r '.customTitle // .title // ""')
            if [ -z "$TITLE" ] || [ "$TITLE" = "null" ]; then
                # 尝试从第一个请求中提取标题
                TITLE=$(echo "$SESSION_DATA" | jq -r '.requests[0].message.text // ""' | head -c 50)
                if [ -z "$TITLE" ] || [ "$TITLE" = "null" ]; then
                    TITLE="未命名会话"
                fi
            fi
            
            LAST_MESSAGE=$(echo "$SESSION_DATA" | jq -r '.lastMessageDate // 0')
            CREATION_DATE=$(echo "$SESSION_DATA" | jq -r '.creationDate // .lastMessageDate // 0')
            IS_EMPTY=$(echo "$SESSION_DATA" | jq -r 'if (.requests | length) == 0 then true else false end')
            
            echo "  添加: $TITLE (ID: $SESSION_ID)"
            
            # 创建索引条目
            NEW_ENTRY=$(jq -n \
                --arg sid "$SESSION_ID" \
                --arg title "$TITLE" \
                --argjson lastMsg "$LAST_MESSAGE" \
                --argjson creationDate "$CREATION_DATE" \
                --argjson isEmpty "$IS_EMPTY" \
                '{
                    sessionId: $sid,
                    title: $title,
                    lastMessageDate: $lastMsg,
                    timing: {
                        startTime: $creationDate,
                        endTime: $lastMsg
                    },
                    initialLocation: "panel",
                    hasPendingEdits: false,
                    isEmpty: $isEmpty,
                    isExternal: false,
                    lastResponseState: 1
                }')
            
            # 添加到索引
            CURRENT_INDEX=$(echo "$CURRENT_INDEX" | jq \
                --arg sid "$SESSION_ID" \
                --argjson entry "$NEW_ENTRY" \
                '.entries[$sid] = $entry')
            
            ((ADDED_COUNT++))
        fi
    done

    echo ""
    echo "扫描统计："
    echo "  总会话文件数: $TOTAL_FILES"
    echo "  索引中缺失: $MISSING_IN_INDEX"
    echo "  已添加到索引: $ADDED_COUNT"
    echo ""

    if [ $ADDED_COUNT -eq 0 ]; then
        echo -e "${GREEN}所有会话都已在索引中，无需更新！${NC}"
        exit 0
    fi

    # 写入数据库
    sqlite3 "$STATE_DB" "UPDATE ItemTable SET value = json('$(echo "$CURRENT_INDEX" | jq -c .)') WHERE key = 'chat.ChatSessionStore.index'"

    echo -e "${GREEN}=== 索引重建完成 ===${NC}"
    FINAL_COUNT=$(echo "$CURRENT_INDEX" | jq '.entries | length')
    echo "索引中总会话数: $FINAL_COUNT"
    echo ""
    echo -e "${YELLOW}请重启 VS Code 以查看所有会话${NC}"
}

# 导入会话函数
import_session() {
    local SESSION_FILE="$1"
    
    # 检查文件是否存在
    if [ ! -f "$SESSION_FILE" ]; then
        echo -e "${RED}错误: 文件不存在: $SESSION_FILE${NC}"
        exit 1
    fi

    # 检查是否为JSON文件
    if ! jq empty "$SESSION_FILE" 2>/dev/null; then
        echo -e "${RED}错误: 不是有效的JSON文件${NC}"
        exit 1
    fi

    # 从文件中提取会话信息
    SESSION_ID=$(jq -r '.sessionId' "$SESSION_FILE")
    CREATION_DATE=$(jq -r '.creationDate' "$SESSION_FILE")
    LAST_MESSAGE_DATE=$(jq -r '.lastMessageDate' "$SESSION_FILE")
    IS_IMPORTED=$(jq -r '.isImported' "$SESSION_FILE")
    REQUEST_COUNT=$(jq -r '.requests | length' "$SESSION_FILE")

    # 尝试提取标题
    TITLE=$(jq -r 'if .requests[0].message.text then .requests[0].message.text elif .requests[0].message then .requests[0].message else "" end' "$SESSION_FILE" | head -c 50)

    if [ -z "$TITLE" ] || [ "$TITLE" = "null" ]; then
        TITLE="未命名会话"
    fi

    echo -e "${YELLOW}=== Copilot Chat 会话导入工具 ===${NC}"
    echo "会话ID: $SESSION_ID"
    echo "标题: $TITLE"
    echo "对话数: $REQUEST_COUNT"
    echo ""

    echo "正在查找目标工作区..."

    # 尝试从会话文件路径中提取源工作区ID作为提示
    SOURCE_WORKSPACE_ID=""
    if [[ "$SESSION_FILE" == *"/workspaceStorage/"* ]]; then
        SOURCE_WORKSPACE_ID=$(echo "$SESSION_FILE" | sed -n 's|.*/workspaceStorage/\([^/]*\)/.*|\1|p')
        if [ -n "$SOURCE_WORKSPACE_ID" ]; then
            echo -e "${YELLOW}检测到会话来自工作区: $SOURCE_WORKSPACE_ID${NC}"
        fi
    fi

    echo ""
    select_workspace "true"

    # 检查工作区目录
    STATE_DB="$CURRENT_WORKSPACE/state.vscdb"
    CHAT_SESSIONS_DIR="$CURRENT_WORKSPACE/chatSessions"

    if [ ! -f "$STATE_DB" ]; then
        echo -e "${RED}错误: 工作区状态数据库不存在: $STATE_DB${NC}"
        exit 1
    fi

    # 创建 chatSessions 目录（如果不存在）
    mkdir -p "$CHAT_SESSIONS_DIR"

    # 复制会话文件
    SESSION_TARGET="$CHAT_SESSIONS_DIR/$SESSION_ID.json"

    if [ -f "$SESSION_TARGET" ]; then
        read -p "会话文件已存在，是否覆盖? (y/n): " OVERWRITE
        if [ "$OVERWRITE" != "y" ]; then
            echo "取消导入"
            exit 0
        fi
    fi

    cp "$SESSION_FILE" "$SESSION_TARGET"
    echo -e "${GREEN}✓ 会话文件已复制${NC}"

    # 更新会话JSON文件，添加必需的字段
    SESSION_JSON=$(cat "$SESSION_TARGET")
    UPDATED_JSON=$(echo "$SESSION_JSON" | jq \
        --arg sid "$SESSION_ID" \
        --arg title "$TITLE" \
        --argjson creationDate "$CREATION_DATE" \
        --argjson lastMsg "$LAST_MESSAGE_DATE" \
        '
        .sessionId = $sid |
        .creationDate = $creationDate |
        .lastMessageDate = $lastMsg |
        .customTitle = $title |
        .hasPendingEdits = false |
        .inputState = {
            contrib: {
                chatDynamicVariableModel: []
            },
            attachments: [],
            mode: {
                id: "agent",
                kind: "agent"
            }
        }
        ')
    echo "$UPDATED_JSON" > "$SESSION_TARGET"
    echo -e "${GREEN}✓ 会话文件已更新${NC}"

    # 备份数据库
    cp "$STATE_DB" "$STATE_DB.backup.$(date +%Y%m%d_%H%M%S)"
    echo -e "${GREEN}✓ 数据库已备份${NC}"

    # 读取当前索引
    CURRENT_INDEX=$(sqlite3 "$STATE_DB" "SELECT value FROM ItemTable WHERE key = 'chat.ChatSessionStore.index'" 2>/dev/null || echo '{"version":1,"entries":{}}')

    # 检查会话是否已存在于索引中
    if echo "$CURRENT_INDEX" | jq -e ".entries.\"$SESSION_ID\"" > /dev/null 2>&1; then
        echo -e "${YELLOW}⚠ 会话已在索引中，将更新信息${NC}"
    fi

    # 确定 isEmpty 状态
    if [ "$REQUEST_COUNT" -eq 0 ]; then
        IS_EMPTY="true"
    else
        IS_EMPTY="false"
    fi

    # 创建新的会话条目（包含新版VS Code所需的所有字段）
    NEW_ENTRY=$(jq -n \
        --arg sid "$SESSION_ID" \
        --arg title "$TITLE" \
        --argjson lastMsg "$LAST_MESSAGE_DATE" \
        --argjson creationDate "$CREATION_DATE" \
        --argjson isEmpty "$IS_EMPTY" \
        '{
            sessionId: $sid,
            title: $title,
            lastMessageDate: $lastMsg,
            timing: {
                startTime: $creationDate,
                endTime: $lastMsg
            },
            initialLocation: "panel",
            hasPendingEdits: false,
            isEmpty: $isEmpty,
            isExternal: false,
            lastResponseState: 1
        }')

    # 更新索引
    UPDATED_INDEX=$(echo "$CURRENT_INDEX" | jq \
        --arg sid "$SESSION_ID" \
        --argjson entry "$NEW_ENTRY" \
        '.entries[$sid] = $entry')

    # 写入数据库
    sqlite3 "$STATE_DB" "UPDATE ItemTable SET value = json('$(echo "$UPDATED_INDEX" | jq -c .)') WHERE key = 'chat.ChatSessionStore.index'"

    echo -e "${GREEN}✓ 索引已更新${NC}"

    # 验证索引是否正确写入
    echo ""
    echo -e "${BLUE}验证导入结果...${NC}"

    VERIFY_INDEX=$(sqlite3 "$STATE_DB" "SELECT value FROM ItemTable WHERE key = 'chat.ChatSessionStore.index'" 2>/dev/null)
    SESSION_IN_INDEX=$(echo "$VERIFY_INDEX" | jq -e ".entries.\"$SESSION_ID\"" > /dev/null 2>&1 && echo "true" || echo "false")

    if [ "$SESSION_IN_INDEX" = "false" ]; then
        echo -e "${YELLOW}⚠ 检测到会话未在索引中，正在修复...${NC}"
        
        # 重新扫描并添加所有缺失的会话
        for session_file in "$CHAT_SESSIONS_DIR"/*.json; do
            if [ ! -f "$session_file" ]; then
                continue
            fi
            
            SID=$(basename "$session_file" .json)
            IN_INDEX=$(echo "$VERIFY_INDEX" | jq -e ".entries.\"$SID\"" > /dev/null 2>&1 && echo "true" || echo "false")
            
            if [ "$IN_INDEX" = "false" ]; then
                SESSION_DATA=$(cat "$session_file")
                STITLE=$(echo "$SESSION_DATA" | jq -r '.customTitle // .title // ""')
                if [ -z "$STITLE" ] || [ "$STITLE" = "null" ]; then
                    STITLE=$(echo "$SESSION_DATA" | jq -r '.requests[0].message.text // ""' | head -c 50)
                    [ -z "$STITLE" ] && STITLE="未命名会话"
                fi
                
                SLAST_MSG=$(echo "$SESSION_DATA" | jq -r '.lastMessageDate // 0')
                SCREATION=$(echo "$SESSION_DATA" | jq -r '.creationDate // .lastMessageDate // 0')
                SIS_EMPTY=$(echo "$SESSION_DATA" | jq -r 'if (.requests | length) == 0 then true else false end')
                
                SNEW_ENTRY=$(jq -n \
                    --arg sid "$SID" \
                    --arg title "$STITLE" \
                    --argjson lastMsg "$SLAST_MSG" \
                    --argjson creationDate "$SCREATION" \
                    --argjson isEmpty "$SIS_EMPTY" \
                    '{
                        sessionId: $sid,
                        title: $title,
                        lastMessageDate: $lastMsg,
                        timing: {startTime: $creationDate, endTime: $lastMsg},
                        initialLocation: "panel",
                        hasPendingEdits: false,
                        isEmpty: $isEmpty,
                        isExternal: false,
                        lastResponseState: 1
                    }')
                
                VERIFY_INDEX=$(echo "$VERIFY_INDEX" | jq \
                    --arg sid "$SID" \
                    --argjson entry "$SNEW_ENTRY" \
                    '.entries[$sid] = $entry')
                
                echo "  添加到索引: $STITLE"
            fi
        done
        
        # 重新写入索引
        sqlite3 "$STATE_DB" "UPDATE ItemTable SET value = json('$(echo "$VERIFY_INDEX" | jq -c .)') WHERE key = 'chat.ChatSessionStore.index'"
        echo -e "${GREEN}✓ 索引已修复${NC}"
    fi

    FINAL_COUNT=$(echo "$VERIFY_INDEX" | jq '.entries | length')
    echo ""
    echo -e "${GREEN}=== 导入成功 ===${NC}"
    echo "当前工作区会话总数: $FINAL_COUNT"
    echo ""
    echo -e "${YELLOW}请重启 VS Code 查看导入的会话${NC}"
}

# 主函数
main() {
    if [ $# -eq 0 ]; then
        # 无参数：重建索引
        rebuild_index
    else
        # 有参数：导入会话
        import_session "$1"
    fi
}

main "$@"
