#pragma once

#include <string>
#include <vector>
#include <map>
#include <memory>
#include <variant>
#include <cstdint>

/// Represents a YAYA value (string, integer, real, array, or hash/dictionary).
///
/// 配列とハッシュは参照カウント付きの共有実体を持ち、書き込み時にだけ複製する
/// （copy-on-write）。値のコピーは O(1) で、巨大な配列を変数から読むたびに
/// 全要素を複製することはない。値セマンティクス（代入後に片方を書き換えても
/// もう片方へ影響しない）は従来どおり保たれる。
class Value {
public:
    enum class Type : std::uint8_t {
        Void,
        String,
        Integer,
        Real,
        Array,
        Dictionary
    };

    using Array = std::vector<Value>;
    using Dict = std::map<std::string, Value>;

    Value() noexcept : type_(Type::Void) { num_.i = 0; }
    explicit Value(const std::string& str) : type_(Type::String), str_(str) { num_.i = 0; }
    explicit Value(std::string&& str) noexcept : type_(Type::String), str_(std::move(str)) { num_.i = 0; }
    explicit Value(int num) noexcept : type_(Type::Integer) { num_.i = num; }
    explicit Value(std::int64_t num) noexcept : type_(Type::Integer) { num_.i = num; }
    explicit Value(double num) noexcept : type_(Type::Real) { num_.d = num; }
    explicit Value(const Array& arr);
    explicit Value(Array&& arr);
    explicit Value(const Dict& dict);
    explicit Value(Dict&& dict);

    Value(const Value&) = default;
    Value(Value&&) noexcept = default;
    Value& operator=(const Value&) = default;
    Value& operator=(Value&&) noexcept = default;

    Type getType() const noexcept { return type_; }
    bool isVoid() const noexcept { return type_ == Type::Void; }
    bool isReal() const noexcept { return type_ == Type::Real; }
    bool isInt() const noexcept { return type_ == Type::Integer; }
    bool isString() const noexcept { return type_ == Type::String; }
    bool isArray() const noexcept { return type_ == Type::Array; }
    bool isDict() const noexcept { return type_ == Type::Dictionary; }

    // Unchecked accessors for hot paths. The caller must have checked the type.
    std::int64_t rawInt() const noexcept { return num_.i; }
    double rawReal() const noexcept { return num_.d; }
    const std::string& rawString() const noexcept { return str_; }
    std::string& rawStringMutable() noexcept { return str_; }
    void setInt(std::int64_t v) noexcept { type_ = Type::Integer; num_.i = v; }

    // Conversion methods
    std::string asString() const;
    int asInt() const { return static_cast<int>(asInt64()); }
    std::int64_t asInt64() const {
        if (type_ == Type::Integer) return num_.i;
        return asInt64Slow();
    }
    double asReal() const;
    const Array& asArray() const;
    /// 書き込み用の配列参照。他の Value と実体を共有している場合は先に複製する。
    Array& asArrayMutable();
    const Dict& asDict() const;
    Dict& asDictMutable();

    // Array operations
    size_t arraySize() const;
    Value arrayGet(size_t index) const;
    /// 要素への読み取り専用ポインタ。配列でない・範囲外なら nullptr。
    const Value* arrayPtr(size_t index) const noexcept;
    void arraySet(size_t index, const Value& value);
    void arrayPush(const Value& value);
    void arrayConcat(const Value& other);

    // Hash (dictionary) helpers. YAYA のハッシュキー規則:
    // 整数と「正規の整数表記の文字列」は同じキー、VOID と空文字列は同じキー。
    static std::string hashKey(const Value& key);
    /// 保存しているキー文字列を YAYA の値へ戻す（整数表記なら整数）。
    static Value hashKeyValue(const std::string& key);
    /// キー順（数値が先で昇順、続いて文字列の辞書順）に並べたキー一覧。
    static std::vector<const std::string*> sortedHashKeys(const Dict& dict);
    const Value* dictFind(const Value& key) const;
    void dictSet(const Value& key, const Value& value);

    // Operators
    bool toBool() const noexcept;
    Value operator+(const Value& other) const;
    Value operator-(const Value& other) const;
    Value operator*(const Value& other) const;
    Value operator/(const Value& other) const;
    Value operator%(const Value& other) const;

    bool operator==(const Value& other) const;
    bool operator!=(const Value& other) const { return !(*this == other); }
    bool operator<(const Value& other) const;
    bool operator>(const Value& other) const { return other < *this; }
    bool operator<=(const Value& other) const { return !(other < *this); }
    bool operator>=(const Value& other) const { return !(*this < other); }

private:
    struct Rep {
        Array arr;
        Dict dict;
    };

    std::int64_t asInt64Slow() const;
    void detach();

    Type type_;
    union {
        std::int64_t i;
        double d;
    } num_;
    std::string str_;
    std::shared_ptr<Rep> rep_;
};
