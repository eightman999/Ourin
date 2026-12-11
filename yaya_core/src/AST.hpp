#pragma once

#include <cstddef>

#include <string>
#include <vector>
#include <memory>
#include <utility>
#include <cstdint>

class Value;

namespace AST {

// 実行時の名前解決キャッシュ。構文木は不変だが、変数スロットや関数の検索結果を
// ノードに覚えさせて、評価のたびに文字列で検索し直すのを避ける。VM が世代番号で
// 無効化を管理する（mutable なのは const な走査から更新するため）。
struct VarCache {
    int nameId = -1;              // 名前の intern ID（未解決は -1）
    bool isLocalName = false;     // '_' 始まり（ローカル変数名）か
    Value* globalSlot = nullptr;  // グローバル変数の格納場所
    std::uint32_t globalGen = 0;  // globalSlot を得たときの世代
    // 「その名前のグローバル変数は無い」と分かったときの世代と変数の個数。変数が増えるか
    // 消えるまで、同じ検索を繰り返さない（関数名や定数関数を名前だけで呼ぶ式が速くなる）。
    std::uint32_t missGen = 0;
    std::size_t missCount = static_cast<std::size_t>(-1);
    std::uint32_t localHint = 0;  // 局所変数表の中で前回見つかった位置
};

struct CallCache {
    int kind = -1;                      // VM::CallKind（未解決は -1）
    const void* builtin = nullptr;      // 組込関数（std::function へのポインタ）
    void* decls = nullptr;              // ユーザー関数の宣言リスト
    std::uint32_t functionGen = 0;      // 上の2つを得たときの世代
    bool resolved = false;
    signed char suppressOutput = -1;    // 文として実行したとき出力候補にしないか（未判定は -1）
};

// 副作用のない整数式として評価を試みるかどうかのヒント。
struct IntHint {
    signed char pure = -1;        // -1: 未判定 / 0: 試さない / 1: 構造上は純粋
    std::uint8_t failures = 0;    // 整数評価に失敗した回数（しきい値で打ち切る）
};

enum class NodeType {
    Function,
    Block,
    Return,
    Assignment,
    If,
    While,
    For,
    Foreach,
    Switch,
    Case,
    WhenClause,
    Break,
    Continue,
    Combine,
    Void,
    BinaryOp,
    UnaryOp,
    Ternary,
    Call,
    Variable,
    Literal,
    ArrayAccess,
    Parallel
};

struct Node {
    NodeType type;
    virtual ~Node() = default;
};

struct LiteralNode : Node {
    std::string value;
    bool isString;
    // シングルクォートの文字列。YAYA では `%(…)` も `%name` も展開しない。
    bool plainString = false;

    explicit LiteralNode(const std::string& v, bool str = false) : value(v), isString(str) {
        type = NodeType::Literal;
    }

    // 0: 未準備 / 1: 定数（constant が有効） / 2: 評価のたびに %() 展開が必要
    mutable int prepared = 0;
    mutable std::shared_ptr<Value> constant;
};

struct VariableNode : Node {
    std::string name;
    
    explicit VariableNode(const std::string& n) : name(n) {
        type = NodeType::Variable;
    }

    mutable VarCache cache;
    mutable CallCache callCache;  // 変数が無いとき関数として呼ぶ場合の解決結果
};

struct BinaryOpNode : Node {
    std::string op;
    std::shared_ptr<Node> left;
    std::shared_ptr<Node> right;
    
    BinaryOpNode(const std::string& o, std::shared_ptr<Node> l, std::shared_ptr<Node> r)
        : op(o), left(l), right(r) {
        type = NodeType::BinaryOp;
    }

    mutable int opcode = -1;  // VM::BinOp（未解決は -1）
    mutable IntHint intHint;
};

struct UnaryOpNode : Node {
    std::string op;
    std::shared_ptr<Node> operand;
    
    UnaryOpNode(const std::string& o, std::shared_ptr<Node> operand)
        : op(o), operand(operand) {
        type = NodeType::UnaryOp;
    }

    mutable int opcode = -1;  // VM::UnOp（未解決は -1）
    mutable IntHint intHint;
};

struct TernaryNode : Node {
    std::shared_ptr<Node> condition;
    std::shared_ptr<Node> trueBranch;
    std::shared_ptr<Node> falseBranch;
    
    TernaryNode(std::shared_ptr<Node> c, std::shared_ptr<Node> t, std::shared_ptr<Node> f)
        : condition(c), trueBranch(t), falseBranch(f) {
        type = NodeType::Ternary;
    }
};

struct CallNode : Node {
    std::string functionName;
    std::vector<std::shared_ptr<Node>> arguments;
    
    CallNode(const std::string& name, const std::vector<std::shared_ptr<Node>>& args)
        : functionName(name), arguments(args) {
        type = NodeType::Call;
    }

    mutable CallCache cache;
};

struct ArrayAccessNode : Node {
    std::string arrayName;
    std::shared_ptr<Node> index;
    
    ArrayAccessNode(const std::string& name, std::shared_ptr<Node> idx)
        : arrayName(name), index(idx) {
        type = NodeType::ArrayAccess;
    }

    mutable VarCache cache;
    mutable CallCache callCache;
    mutable IntHint indexHint;
};

struct AssignmentNode : Node {
    std::string variableName;
    std::shared_ptr<Node> value;
    
    AssignmentNode(const std::string& name, std::shared_ptr<Node> val)
        : variableName(name), value(val) {
        type = NodeType::Assignment;
    }

    mutable VarCache cache;
};

struct ReturnNode : Node {
    std::shared_ptr<Node> value;
    
    explicit ReturnNode(std::shared_ptr<Node> val) : value(val) {
        type = NodeType::Return;
    }
};

// YAYA の `--`。出力候補エリアを次へ切り替える。
struct CombineNode : Node {
    CombineNode() {
        type = NodeType::Combine;
    }
};

// `void expression`。式の副作用だけを実行し、結果を出力候補から除外する。
struct VoidNode : Node {
    std::shared_ptr<Node> expression;

    explicit VoidNode(std::shared_ptr<Node> expr) : expression(std::move(expr)) {
        type = NodeType::Void;
    }
};

struct IfNode : Node {
    std::shared_ptr<Node> condition;
    std::vector<std::shared_ptr<Node>> thenBody;
    std::vector<std::shared_ptr<Node>> elseBody;
    
    IfNode(std::shared_ptr<Node> cond,
           const std::vector<std::shared_ptr<Node>>& then,
           const std::vector<std::shared_ptr<Node>>& els)
        : condition(cond), thenBody(then), elseBody(els) {
        type = NodeType::If;
    }
};

struct WhileNode : Node {
    std::shared_ptr<Node> condition;
    std::vector<std::shared_ptr<Node>> body;
    
    WhileNode(std::shared_ptr<Node> cond, const std::vector<std::shared_ptr<Node>>& b)
        : condition(cond), body(b) {
        type = NodeType::While;
    }
};

struct ForNode : Node {
    std::shared_ptr<Node> init;   // optional (may be null)
    std::shared_ptr<Node> cond;   // optional (null == always true)
    std::shared_ptr<Node> incr;   // optional (may be null)
    std::vector<std::shared_ptr<Node>> body;

    ForNode(std::shared_ptr<Node> i, std::shared_ptr<Node> c, std::shared_ptr<Node> inc,
            const std::vector<std::shared_ptr<Node>>& b)
        : init(i), cond(c), incr(inc), body(b) {
        type = NodeType::For;
    }
};

struct ForeachNode : Node {
    std::shared_ptr<Node> arrayExpr; // expression yielding the array to iterate
    std::string varName;             // value variable name
    std::string keyName;             // optional key/index variable name
    std::vector<std::shared_ptr<Node>> body;

    ForeachNode(std::shared_ptr<Node> arr, const std::string& var,
                const std::vector<std::shared_ptr<Node>>& b, const std::string& key = "")
        : arrayExpr(arr), varName(var), keyName(key), body(b) {
        type = NodeType::Foreach;
    }

    mutable VarCache cache;
};

struct BlockNode : Node {
    std::vector<std::shared_ptr<Node>> statements;

    explicit BlockNode(const std::vector<std::shared_ptr<Node>>& stmts)
        : statements(stmts) {
        type = NodeType::Block;
    }
};

struct FunctionNode : Node {
    std::string name;
    std::vector<std::shared_ptr<Node>> body;
    // 関数の型修飾子（YAYA: void / array / sequential / nonoverload / when 等）。未指定は空。
    std::string functionType;

    FunctionNode(const std::string& n, const std::vector<std::shared_ptr<Node>>& b)
        : name(n), body(b) {
        type = NodeType::Function;
    }

    // functionType を解析した結果（-1 は未解析）。bit0: array, bit1: sequential, bit2: void
    mutable int typeFlags = -1;
};

struct SwitchNode : Node {
    std::shared_ptr<Node> expression;
    std::vector<std::vector<std::shared_ptr<Node>>> areas;

    SwitchNode(std::shared_ptr<Node> expr, std::vector<std::vector<std::shared_ptr<Node>>> outputAreas)
        : expression(std::move(expr)), areas(std::move(outputAreas)) {
        type = NodeType::Switch;
    }
};

// A single 'when v1, v2, ... { body }' clause inside a case expression.
struct WhenClauseNode : Node {
    std::vector<std::shared_ptr<Node>> matchValues;  // comma-separated match expressions
    std::vector<std::shared_ptr<Node>> body;         // block body to run when any value matches

    WhenClauseNode(const std::vector<std::shared_ptr<Node>>& vals,
                   const std::vector<std::shared_ptr<Node>>& b)
        : matchValues(vals), body(b) {
        type = NodeType::WhenClause;
    }
};

// 'case expr { when ... { } ... others { } }' — evaluates expr once and runs the
// first matching when clause (or the others/default fallback).
struct CaseNode : Node {
    std::shared_ptr<Node> expression;                       // evaluated exactly once
    std::vector<std::shared_ptr<WhenClauseNode>> whenClauses;
    std::vector<std::shared_ptr<Node>> othersBody;          // optional others/default body

    CaseNode(std::shared_ptr<Node> expr,
             const std::vector<std::shared_ptr<WhenClauseNode>>& clauses,
             const std::vector<std::shared_ptr<Node>>& others)
        : expression(expr), whenClauses(clauses), othersBody(others) {
        type = NodeType::Case;
    }
};

// 'parallel expr' — 式が返す配列を個々の出力候補として展開する（YAYA の parallel 修飾子）。
// array/sequential 関数の候補収集では各要素を個別に積み、それ以外の文脈では1要素を
// ランダムに選択して返す。
struct ParallelNode : Node {
    std::shared_ptr<Node> expr;

    explicit ParallelNode(std::shared_ptr<Node> e) : expr(e) {
        type = NodeType::Parallel;
    }
};

struct BreakNode : Node {
    BreakNode() {
        type = NodeType::Break;
    }
};

struct ContinueNode : Node {
    ContinueNode() {
        type = NodeType::Continue;
    }
};

} // namespace AST
