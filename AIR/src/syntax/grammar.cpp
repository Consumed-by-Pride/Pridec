#include "predict.hpp"

namespace air4::syntax {
using R = RuleId;
using T = Tag;
using U = Role;

void Grammar::add(R id, std::initializer_list<Symbol> rhs) {
    rules.push_back({id, vector<Symbol>(rhs)});
}

void Grammar::common() {
    add(R::File, {T::Air, R::Envelope, R::AirFunctions, T::RightBrace});
    add(R::File, {T::Lair, R::Envelope, R::LairFunctions, T::RightBrace});
    add(R::Envelope, {T::Version, T::Semicolon, T::Module, {T::Global, U::Module}, T::LeftBrace});
    add(R::Visibility, {T::Public});
    add(R::Visibility, {});
    add(R::Signature, {{T::Global, U::Function}, R::Params, T::Arrow, T::Type});
    add(R::Params, {T::LeftParen, R::MaybeParam, T::RightParen});
    add(R::MaybeParam, {R::Param, R::MoreParams});
    add(R::MaybeParam, {});
    add(R::MoreParams, {T::Comma, R::Param, R::MoreParams});
    add(R::MoreParams, {});
    add(R::Param, {{T::Local, U::Parameter}, T::Colon, T::Type});
    for (auto [word, tag] : keywords) {
        if (primitive(tag))
            add(R::Primitive, {tag});
        if (conversion(tag))
            add(R::Conversion, {tag});
    }
}

void Grammar::air() {
    add(R::AirFunctions, {R::Visibility,
                          T::Def,
                          R::Signature,
                          T::As,
                          {T::Destination, U::Consumer},
                          R::AirBody,
                          R::AirFunctions});
    // `extern def @name(params) -> type;` — signature only, no consumer and
    // no body (mirrors the `extern` production in specs/air.md).
    add(R::AirFunctions, {{T::Word, U::Extern},
                          T::Def,
                          R::Signature,
                          T::Semicolon,
                          R::AirFunctions});
    add(R::AirFunctions, {});
    add(R::AirBody, {T::LeftBrace, R::AirCommand, T::RightBrace});
    add(R::AirCommand,
        {T::Let, {T::Local, U::Result}, T::Equal, R::AirOperation, T::Semicolon, R::AirCommand});
    add(R::AirCommand,
        {T::CutOpen, R::AirValue, T::Bar, {T::Destination, U::Receiver}, T::CutClose});
    add(R::AirCommand, {T::If, R::AirValue, R::AirBody, T::Else, R::AirBody});
    add(R::AirCommand,
        {T::Join, {T::Destination, U::Join}, R::Params, R::AirBody, T::In, R::AirBody});
    add(R::AirCommand, {T::Jump, {T::Destination, U::JumpTarget}, R::AirArguments, T::Semicolon});
    add(R::AirCommand, {T::Trap, T::Semicolon});
    add(R::AirOperation,
        {R::Primitive, T::LeftParen, R::AirValue, T::Comma, R::AirValue, T::RightParen});
    add(R::AirOperation,
        {R::Conversion, T::LeftParen, R::AirValue, T::RightParen, T::Colon, T::Type});
    add(R::AirOperation,
        {T::Load, T::LeftParen, R::AirValue, T::RightParen, T::Colon, T::Type});
    add(R::AirOperation,
        {T::VLoad, T::LeftParen, R::AirValue, T::RightParen, T::Colon, T::Type});
    add(R::AirOperation,
        {T::Stack, T::LeftParen, R::AirValue, T::RightParen, T::Colon, T::Type});
    add(R::AirOperation,
        {T::Fnptr, T::LeftParen, {T::Global, U::Callee}, T::RightParen, T::Colon, T::Type});
    add(R::AirOperation,
        {T::Calli, R::AirArguments, T::Colon, T::Type});
    add(R::AirOperation,
        {T::Store, T::LeftParen, R::AirValue, T::Comma, R::AirValue, T::RightParen});
    add(R::AirOperation,
        {T::VStore, T::LeftParen, R::AirValue, T::Comma, R::AirValue, T::RightParen});
    add(R::AirOperation,
        {T::Addr, T::LeftParen, R::AirValue, T::Comma, R::AirValue, T::RightParen});
    add(R::AirOperation, {T::Call, {T::Global, U::Callee}, R::AirArguments});
    add(R::AirValue, {{T::Local, U::Operand}});
    add(R::AirValue, {T::Integer, T::Colon, T::Type});
    add(R::AirValue, {{T::Version, U::Decimal}, T::Colon, T::Type});
    add(R::AirArguments, {T::LeftParen, R::AirFirst, T::RightParen});
    add(R::AirFirst, {R::AirValue, R::AirMore});
    add(R::AirFirst, {});
    add(R::AirMore, {T::Comma, R::AirValue, R::AirMore});
    add(R::AirMore, {});
}

void Grammar::lair() {
    add(R::LairFunctions, {R::Visibility, T::Fn, R::Signature, R::LairBody, R::LairFunctions});
    // `extern fn @name(params) -> type;` — signature only, no body (the
    // LAIR spelling of air.md's `extern def` production).
    add(R::LairFunctions, {{T::Word, U::Extern}, T::Fn, R::Signature, T::Semicolon, R::LairFunctions});
    add(R::LairFunctions, {});
    add(R::LairBody, {T::LeftBrace,
                      {T::Destination, U::Entry},
                      T::Colon,
                      R::LairCommand,
                      R::LairBlocks,
                      T::RightBrace});
    add(R::LairBlocks,
        {{T::Destination, U::Block}, R::Params, T::Colon, R::LairCommand, R::LairBlocks});
    add(R::LairBlocks, {});
    add(R::LairCommand, {{T::Local, U::Result},
                         T::Equal,
                         R::LairOperation,
                         T::Colon,
                         T::Type,
                         T::Semicolon,
                         R::LairCommand});
    add(R::LairCommand, {T::Return, R::LairValue, T::Semicolon});
    add(R::LairCommand, {T::Trap, T::Semicolon});
    add(R::LairCommand, {T::Jump, R::Edge, T::Semicolon});
    add(R::LairCommand,
        {T::Branch, R::LairValue, T::Comma, R::Edge, T::Comma, R::Edge, T::Semicolon});
    add(R::LairOperation, {R::Primitive, R::LairValue, T::Comma, R::LairValue});
    add(R::LairOperation, {R::Conversion, R::LairValue});
    add(R::LairOperation, {T::Load, R::LairValue});
    add(R::LairOperation, {T::VLoad, R::LairValue});
    add(R::LairOperation, {T::Store, R::LairValue, T::Comma, R::LairValue});
    add(R::LairOperation, {T::VStore, R::LairValue, T::Comma, R::LairValue});
    add(R::LairOperation, {T::Addr, R::LairValue, T::Comma, R::LairValue});
    add(R::LairOperation, {T::Call, {T::Global, U::Callee}, R::LairArguments});
    add(R::LairValue, {{T::Local, U::Operand}});
    add(R::LairValue, {T::Integer});
    add(R::LairValue, {{T::Version, U::Decimal}});
    add(R::LairArguments, {T::LeftParen, R::LairFirst, T::RightParen});
    add(R::LairFirst, {R::LairValue, R::LairMore});
    add(R::LairFirst, {});
    add(R::LairMore, {T::Comma, R::LairValue, R::LairMore});
    add(R::LairMore, {});
    add(R::Edge, {{T::Destination, U::EdgeTarget}, R::LairArguments});
}

Grammar::Starts Grammar::starts(std::span<const Symbol> sequence) const {
    Starts result;
    for (const auto& symbol : sequence) {
        if (symbol.is_terminal()) {
            result.tags.set(static_cast<size_t>(symbol.terminal.tag));
            return result;
        }
        auto first = row(symbol.rule).first;
        result.tags |= first.tags;
        if (!first.nullable)
            return result;
    }
    result.nullable = true;
    return result;
}

void Grammar::first_sets() {
    bool changed;
    do {
        changed = false;
        for (const auto& rule : rules) {
            auto& known = row(rule.lhs).first;
            auto derived = starts(rule.rhs);
            auto previous = known;
            known.tags |= derived.tags;
            known.nullable |= derived.nullable;
            changed |= known.tags != previous.tags || known.nullable != previous.nullable;
        }
    } while (changed);
}

void Grammar::follow_sets() {
    row(R::File).follow.set(static_cast<size_t>(T::Eof));
    bool changed;
    do {
        changed = false;
        for (const auto& production : rules) {
            auto sequence = std::span(production.rhs);
            for (size_t i = 0; i < sequence.size(); ++i) {
                auto& symbol = sequence[i];
                if (symbol.is_terminal())
                    continue;
                auto& follow = row(symbol.rule).follow;
                auto before = follow;
                auto rest = starts(sequence.subspan(i + 1));
                follow |= rest.tags;
                if (rest.nullable)
                    follow |= row(production.lhs).follow;
                changed |= before != follow;
            }
        }
    } while (changed);
}

void Grammar::build_table() {
    for (size_t i = 0; i < rules.size(); ++i) {
        auto& rule = rules[i];
        auto& target = row(rule.lhs);
        auto look = starts(rule.rhs);
        if (look.nullable)
            look.tags |= target.follow;
        if (look.tags.none())
            throw std::logic_error("unproductive prefix production");
        for (size_t k = 0; k < tag_count; ++k) {
            if (!look.tags[k])
                continue;
            auto& slot = target.transition[k];
            if (slot)
                throw std::logic_error("conflicting predictive grammar alternatives");
            slot = i + 1;
        }
    }
    for (const auto& rule : rows) {
        if (rule.follow.none() || rule.first.tags.none())
            throw std::logic_error("incomplete predictive grammar");
    }
}

Grammar::Grammar() {
    common();
    air();
    lair();
    first_sets();
    follow_sets();
    build_table();
}

const Grammar& Grammar::get() {
    // No tables or initialization cost on strict compilation paths.
    static const Grammar grammar;
    return grammar;
}

const vector<Symbol>* Grammar::select(RuleId rule, Tag tag) const {
    auto slot = row(rule).transition.at(static_cast<size_t>(tag));
    return slot ? &rules[slot - 1].rhs : nullptr;
}

vector<Tag> Grammar::possible(std::span<const Symbol> stack) const {
    // FIRST of the actual continuation, not the union of all its callers'
    // FOLLOW sets. This matters for shared parameter and visibility rules.
    Set valid;
    for (auto it = stack.rbegin(); it != stack.rend(); ++it) {
        if (it->is_terminal()) {
            valid.set(static_cast<size_t>(it->terminal.tag));
            break;
        }
        const auto& first = row(it->rule).first;
        valid |= first.tags;
        if (!first.nullable)
            break;
    }
    vector<Tag> result;
    for (size_t i = 0; i < tag_count; ++i) {
        if (valid[i])
            result.push_back(static_cast<Tag>(i));
    }
    return result;
}
} // namespace air4::syntax
