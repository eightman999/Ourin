#include "Value.hpp"
#include <cerrno>
#include "RandomEngine.hpp"
#include <algorithm>
#include <cstdlib>
#include <sstream>
#include <stdexcept>
#include <random>

Value::Value(const Array& arr) : type_(Type::Array), rep_(std::make_shared<Rep>()) {
    num_.i = 0;
    rep_->arr = arr;
}

Value::Value(Array&& arr) : type_(Type::Array), rep_(std::make_shared<Rep>()) {
    num_.i = 0;
    rep_->arr = std::move(arr);
}

Value::Value(const Dict& dict) : type_(Type::Dictionary), rep_(std::make_shared<Rep>()) {
    num_.i = 0;
    rep_->dict = dict;
}

Value::Value(Dict&& dict) : type_(Type::Dictionary), rep_(std::make_shared<Rep>()) {
    num_.i = 0;
    rep_->dict = std::move(dict);
}

namespace {
// Format a double trimming trailing zeros: 1.5 -> "1.5", 2.0 -> "2", 3.14 -> "3.14".
std::string formatReal(double v) {
    std::ostringstream oss;
    oss << v;
    std::string s = oss.str();
    // If there's a decimal point, strip trailing zeros (and a trailing '.').
    if (s.find('.') != std::string::npos && s.find('e') == std::string::npos &&
        s.find('E') == std::string::npos) {
        size_t last = s.find_last_not_of('0');
        if (s[last] == '.') last--; // drop the dangling dot too
        s.erase(last + 1);
    }
    return s;
}

const Value::Array& emptyArray() {
    static const Value::Array empty;
    return empty;
}

const Value::Dict& emptyDict() {
    static const Value::Dict empty;
    return empty;
}

// "0", "9", "-3" のような正規の整数表記か（"09"、"+1"、"-0" は文字列扱い）。
bool isCanonicalIntegerKey(const std::string& key) {
    if (key.empty()) return false;
    size_t pos = 0;
    if (key[0] == '-') {
        if (key.size() == 1) return false;
        pos = 1;
    }
    if (key.size() - pos > 18) return false;
    if (key[pos] == '0') return key.size() == 1; // "0" のみ（"-0"、"09" は不可）
    for (size_t i = pos; i < key.size(); ++i) {
        if (key[i] < '0' || key[i] > '9') return false;
    }
    return true;
}
} // namespace

void Value::detach() {
    if (!rep_) {
        rep_ = std::make_shared<Rep>();
    } else if (rep_.use_count() > 1) {
        rep_ = std::make_shared<Rep>(*rep_);
    }
}

std::string Value::asString() const {
    switch (type_) {
        case Type::String:
            return str_;
        case Type::Integer:
            return std::to_string(num_.i);
        case Type::Real:
            return formatReal(num_.d);
        case Type::Void:
            return "";
        case Type::Array: {
            // For arrays, randomly select one element
            // This matches YAYA/SHIORI behavior where arrays are script candidates
            const auto& arr = asArray();
            if (!arr.empty()) {
                std::uniform_int_distribution<size_t> dis(0, arr.size() - 1);
                size_t randomIndex = dis(yaya_rng::engine());
                return arr[randomIndex].asString();
            }
            return "";
        }
        case Type::Dictionary: {
            // ハッシュは「キー=値」をキー順にカンマ区切りで並べる。
            const auto& dict = asDict();
            std::string out;
            bool first = true;
            for (const auto* key : sortedHashKeys(dict)) {
                if (!first) out += ',';
                first = false;
                out += *key;
                out += '=';
                out += dict.at(*key).asString();
            }
            return out;
        }
        default:
            return "";
    }
}

std::int64_t Value::asInt64Slow() const {
    switch (type_) {
        case Type::Integer:
            return num_.i;
        case Type::Real:
            return static_cast<std::int64_t>(num_.d); // truncate toward zero
        case Type::String:
            {
                // std::stoll と同じ結果（変換できない・範囲外は 0）を、例外を投げずに得る。
                if (str_.empty()) return 0;
                errno = 0;
                char* end = nullptr;
                const long long parsed = std::strtoll(str_.c_str(), &end, 10);
                if (end == str_.c_str() || errno == ERANGE) return 0;
                return parsed;
            }
        default:
            return 0;
    }
}

double Value::asReal() const {
    switch (type_) {
        case Type::Real:
            return num_.d;
        case Type::Integer:
            return static_cast<double>(num_.i);
        case Type::String:
            {
                if (str_.empty()) return 0.0;
                errno = 0;
                char* end = nullptr;
                const double parsed = std::strtod(str_.c_str(), &end);
                if (end == str_.c_str() || errno == ERANGE) return 0.0;
                return parsed;
            }
        default:
            return 0.0;
    }
}

const Value::Array& Value::asArray() const {
    if (type_ != Type::Array) {
        throw std::runtime_error("Value is not an array");
    }
    return rep_ ? rep_->arr : emptyArray();
}

Value::Array& Value::asArrayMutable() {
    if (type_ != Type::Array) {
        throw std::runtime_error("Value is not an array");
    }
    detach();
    return rep_->arr;
}

const Value::Dict& Value::asDict() const {
    if (type_ != Type::Dictionary) {
        throw std::runtime_error("Value is not a dictionary");
    }
    return rep_ ? rep_->dict : emptyDict();
}

Value::Dict& Value::asDictMutable() {
    if (type_ != Type::Dictionary) {
        throw std::runtime_error("Value is not a dictionary");
    }
    detach();
    return rep_->dict;
}

bool Value::toBool() const noexcept {
    switch (type_) {
        case Type::Void:
            return false;
        case Type::Integer:
            return num_.i != 0;
        case Type::Real:
            return num_.d != 0.0;
        case Type::String:
            return !str_.empty();
        case Type::Array:
            return rep_ && !rep_->arr.empty();
        case Type::Dictionary:
            return rep_ && !rep_->dict.empty();
        default:
            return false;
    }
}

Value Value::operator+(const Value& other) const {
    // Integer addition (hot path)
    if (type_ == Type::Integer && other.type_ == Type::Integer) {
        return Value(num_.i + other.num_.i);
    }
    // String concatenation takes precedence
    if (type_ == Type::String || other.type_ == Type::String) {
        if (type_ == Type::String && other.type_ == Type::String) {
            std::string joined;
            joined.reserve(str_.size() + other.str_.size());
            joined += str_;
            joined += other.str_;
            return Value(std::move(joined));
        }
        return Value(asString() + other.asString());
    }
    // Numeric promotion: if either operand is Real, result is Real
    if (type_ == Type::Real || other.type_ == Type::Real) {
        return Value(asReal() + other.asReal());
    }
    // Integer addition. YAYA では VOID（未定義の変数・範囲外の要素）は 0 として整数に足す。
    if ((type_ == Type::Integer || type_ == Type::Void) &&
        (other.type_ == Type::Integer || other.type_ == Type::Void) &&
        !(type_ == Type::Void && other.type_ == Type::Void)) {
        return Value(asInt64() + other.asInt64());
    }
    return Value();
}

Value Value::operator-(const Value& other) const {
    if (type_ == Type::Integer && other.type_ == Type::Integer) {
        return Value(num_.i - other.num_.i);
    }
    if (type_ == Type::Real || other.type_ == Type::Real) {
        return Value(asReal() - other.asReal());
    }
    return Value(asInt64() - other.asInt64());
}

Value Value::operator*(const Value& other) const {
    if (type_ == Type::Integer && other.type_ == Type::Integer) {
        return Value(num_.i * other.num_.i);
    }
    if (type_ == Type::Real || other.type_ == Type::Real) {
        return Value(asReal() * other.asReal());
    }
    return Value(asInt64() * other.asInt64());
}

Value Value::operator/(const Value& other) const {
    // Real division if either operand is Real
    if (type_ == Type::Real || other.type_ == Type::Real) {
        double divisor = other.asReal();
        if (divisor == 0.0) return Value(0.0);
        return Value(asReal() / divisor);
    }
    std::int64_t divisor = other.asInt64();
    if (divisor == 0) return Value(0);
    const std::int64_t dividend = asInt64();
    // INT64_MIN / -1 overflows (SIGFPE on x86); wrap like two's-complement negation.
    if (divisor == -1) return Value(static_cast<std::int64_t>(0 - static_cast<std::uint64_t>(dividend)));
    return Value(dividend / divisor);
}

Value Value::operator%(const Value& other) const {
    std::int64_t divisor = other.asInt64();
    if (divisor == 0) return Value(0);
    if (divisor == -1) return Value(0);
    return Value(asInt64() % divisor);
}

bool Value::operator==(const Value& other) const {
    if (type_ == Type::Integer && other.type_ == Type::Integer) {
        return num_.i == other.num_.i;
    }
    // Numeric comparison across Int/Real
    bool thisNum = (type_ == Type::Integer || type_ == Type::Real);
    bool otherNum = (other.type_ == Type::Integer || other.type_ == Type::Real);
    if (thisNum && otherNum) {
        return asReal() == other.asReal();
    }
    if (type_ != other.type_) {
        // Allow comparison between string and int
        return asString() == other.asString();
    }
    switch (type_) {
        case Type::String:
            return str_ == other.str_;
        case Type::Void:
            return true;
        case Type::Dictionary: {
            const auto& a = asDict();
            const auto& b = other.asDict();
            if (a.size() != b.size()) return false;
            auto ia = a.begin();
            auto ib = b.begin();
            for (; ia != a.end(); ++ia, ++ib) {
                if (ia->first != ib->first || !(ia->second == ib->second)) return false;
            }
            return true;
        }
        default:
            return false;
    }
}

bool Value::operator<(const Value& other) const {
    if (type_ == Type::Integer && other.type_ == Type::Integer) {
        return num_.i < other.num_.i;
    }
    // Numeric comparison across Int/Real
    bool thisNum = (type_ == Type::Integer || type_ == Type::Real);
    bool otherNum = (other.type_ == Type::Integer || other.type_ == Type::Real);
    if (thisNum && otherNum) {
        return asReal() < other.asReal();
    }
    return asString() < other.asString();
}

// Array operations
size_t Value::arraySize() const {
    if (type_ == Type::Array && rep_) {
        return rep_->arr.size();
    }
    return 0;
}

Value Value::arrayGet(size_t index) const {
    if (type_ == Type::Array && rep_ && index < rep_->arr.size()) {
        return rep_->arr[index];
    }
    return Value();
}

const Value* Value::arrayPtr(size_t index) const noexcept {
    if (type_ == Type::Array && rep_ && index < rep_->arr.size()) {
        return &rep_->arr[index];
    }
    return nullptr;
}

void Value::arraySet(size_t index, const Value& value) {
    if (type_ == Type::Array) {
        // `value` may alias an element of this very array; copy before a possible reallocation.
        Value copy = value;
        auto& arr = asArrayMutable();
        if (index >= arr.size()) {
            arr.resize(index + 1);
        }
        arr[index] = std::move(copy);
    }
}

void Value::arrayPush(const Value& value) {
    if (type_ == Type::Array) {
        Value copy = value;
        asArrayMutable().push_back(std::move(copy));
    }
}

void Value::arrayConcat(const Value& other) {
    if (type_ == Type::Array) {
        if (other.type_ == Type::Array) {
            // Concatenate arrays. Hold the source alive: `other` may share storage with us.
            const Value source = other;
            const auto& otherArray = source.asArray();
            auto& arr = asArrayMutable();
            arr.insert(arr.end(), otherArray.begin(), otherArray.end());
        } else {
            // Add single element
            Value copy = other;
            asArrayMutable().push_back(std::move(copy));
        }
    }
}

// Hash helpers

std::string Value::hashKey(const Value& key) {
    switch (key.type_) {
        case Type::Integer:
            return std::to_string(key.num_.i);
        case Type::Real: {
            const double d = key.num_.d;
            const auto truncated = static_cast<std::int64_t>(d);
            if (static_cast<double>(truncated) == d) return std::to_string(truncated);
            return formatReal(d);
        }
        case Type::String:
            return key.str_;
        default:
            return std::string();
    }
}

Value Value::hashKeyValue(const std::string& key) {
    if (isCanonicalIntegerKey(key)) {
        return Value(static_cast<std::int64_t>(std::strtoll(key.c_str(), nullptr, 10)));
    }
    return Value(key);
}

std::vector<const std::string*> Value::sortedHashKeys(const Dict& dict) {
    std::vector<const std::string*> numeric;
    std::vector<const std::string*> textual;
    numeric.reserve(dict.size());
    for (const auto& entry : dict) {
        (isCanonicalIntegerKey(entry.first) ? numeric : textual).push_back(&entry.first);
    }
    std::sort(numeric.begin(), numeric.end(), [](const std::string* a, const std::string* b) {
        return std::strtoll(a->c_str(), nullptr, 10) < std::strtoll(b->c_str(), nullptr, 10);
    });
    // textual は std::map の順（バイト列の辞書順）のまま。
    numeric.insert(numeric.end(), textual.begin(), textual.end());
    return numeric;
}

const Value* Value::dictFind(const Value& key) const {
    if (type_ != Type::Dictionary || !rep_) return nullptr;
    const auto found = rep_->dict.find(hashKey(key));
    return found == rep_->dict.end() ? nullptr : &found->second;
}

void Value::dictSet(const Value& key, const Value& value) {
    if (type_ != Type::Dictionary) return;
    Value copy = value;
    asDictMutable()[hashKey(key)] = std::move(copy);
}
