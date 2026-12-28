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
    // `(a, b, ...)` — after a comma, `ParamTail` picks either another
    // parameter (which may continue the list) or the trailing `...`. The
    // list does not recurse through `ParamTail` itself: that would push
    // FIRST(MoreParams) into FOLLOW(MoreParams) through the nullable
    // cycle and collide the empty alternative with the comma.
    add(R::MoreParams, {T::Comma, R::ParamTail});
    add(R::MoreParams, {});
    add(R::ParamTail, {R::Param, R::MoreParams});
    add(R::ParamTail, {T::Ellipsis});
    add(R::Param, {{T::Local, U::Parameter}, T::Colon, T::Type});
    for (auto [word, tag] : keywords) {
        // `select` is primitive for the parser (a value operation) but it is
        // the one three-operand operator, so it has its own alternatives below
        // rather than sharing `Primitive`'s two-operand shape.
        if (primitive(tag) && tag != T::Select)
            add(R::Primitive, {tag});
        if (conversion(tag))
            add(R::Conversion, {tag});
    }
}

void Grammar::air() {
    // Visibility is consumed before the keyword that selects the
    // declaration shape, so `pub def` and `pub global` share one token of
    // lookahead while `pub extern` stays outside the language — exactly
    // what specs/air.md spells out.
    add(R::AirFunctions, {R::Visibility, R::AirDeclBody, R::AirFunctions});
    // `extern def @name(params) -> type;` and `extern global @g : type;` —
    // signature/storage only, no consumer and no body.
    add(R::AirFunctions, {{T::Word, U::Extern}, R::ExternDeclBody, R::AirFunctions});
    add(R::AirFunctions, {});
    add(R::AirDeclBody, {T::Def, R::Signature, T::As, {T::Destination, U::Consumer}, R::AirBody});
    add(R::AirDeclBody,
        {T::GlobalDecl, {T::Global, U::Storage}, T::Colon, T::Type, T::Equal, R::GInit,
         T::Semicolon});
    add(R::ExternDeclBody, {T::Def, R::Signature, T::Semicolon});
    add(R::ExternDeclBody,
        {T::GlobalDecl, {T::Global, U::Storage}, T::Colon, T::Type, T::Semicolon});
    // A global initializer is a literal with its own annotation; a local
    // reference never initializes storage.
    add(R::GInit, {T::Integer, T::Colon, T::Type});
    add(R::GInit, {{T::Version, U::Decimal}, T::Colon, T::Type});
    // A byte blob: a string whose bytes fill the global; its type is the
    // element type (`u8`), and the string carries its own NUL terminator.
    add(R::GInit, {T::String, T::Colon, T::Type});
    add(R::AirBody, {T::LeftBrace, R::AirCommand, T::RightBrace});
    add(R::AirCommand,
        {T::Let, R::LetNames, T::Equal, R::AirOperation, T::Semicolon, R::AirCommand});
    // Several result names are an asm-only shape: every other operation
    // produces exactly one value (specs/air.md).
    add(R::LetNames, {{T::Local, U::Result}, R::MoreNames});
    add(R::MoreNames, {T::Comma, {T::Local, U::Result}, R::MoreNames});
    add(R::MoreNames, {});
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
        {T::Select, T::LeftParen, R::AirValue, T::Comma, R::AirValue, T::Comma, R::AirValue,
         T::RightParen});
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
    add(R::AirOperation,
        {T::Gptr, T::LeftParen, {T::Global, U::Storage}, T::RightParen, T::Colon, T::Type});
    add(R::AirOperation,
        {T::Asm, T::String, T::Comma, T::String, T::Comma, R::AirArguments, T::Colon, T::Type});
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
    add(R::LairFunctions, {R::Visibility, R::LairDeclBody, R::LairFunctions});
    // `extern fn @name(params) -> type;` and `extern global @g : type;` —
    // signature/storage only, no body (the LAIR spelling of air.md).
    add(R::LairFunctions,
        {{T::Word, U::Extern}, R::LairExternDeclBody, R::LairFunctions});
    add(R::LairFunctions, {});
    add(R::LairDeclBody, {T::Fn, R::Signature, R::LairBody});
    add(R::LairDeclBody,
        {T::GlobalDecl, {T::Global, U::Storage}, T::Colon, T::Type, T::Equal, R::LairGInit,
         T::Semicolon});
    add(R::LairExternDeclBody, {T::Fn, R::Signature, T::Semicolon});
    add(R::LairExternDeclBody,
        {T::GlobalDecl, {T::Global, U::Storage}, T::Colon, T::Type, T::Semicolon});
    // LAIR literals carry their width from the operand context, so the
    // initializer is a bare natural or decimal.
    add(R::LairGInit, {T::Integer});
    add(R::LairGInit, {{T::Version, U::Decimal}});
    add(R::LairGInit, {T::String});
    add(R::LairBody, {T::LeftBrace,
                      {T::Destination, U::Entry},
                      T::Colon,
                      R::LairCommand,
                      R::LairBlocks,
                      T::RightBrace});
    add(R::LairBlocks,
        {{T::Destination, U::Block}, R::Params, T::Colon, R::LairCommand, R::LairBlocks});
    add(R::LairBlocks, {});
    add(R::LairCommand, {R::LetNames,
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
    add(R::LairOperation, {T::Stack, R::LairValue});
    add(R::LairOperation, {T::Store, R::LairValue, T::Comma, R::LairValue});
    add(R::LairOperation, {T::VStore, R::LairValue, T::Comma, R::LairValue});
    add(R::LairOperation, {T::Select, R::LairValue, T::Comma, R::LairValue, T::Comma, R::LairValue});
    // A scaled address is the same two operands plus an optional element size;
    // an optional suffix needs the tail factored out to stay one-token
    // predictable.
    add(R::LairOperation, {T::Addr, R::LairValue, T::Comma, R::LairValue, R::LairScale});
    add(R::LairScale, {T::Comma, R::LairValue});
    add(R::LairScale, {});
    add(R::LairOperation, {T::Call, {T::Global, U::Callee}, R::LairArguments});
    add(R::LairOperation, {T::Calli, R::LairArguments});
    add(R::LairOperation, {T::Gptr, {T::Global, U::Storage}});
    add(R::LairOperation, {T::Fnptr, {T::Global, U::Callee}});
    add(R::LairOperation, {T::Asm, T::String, T::Comma, T::String, T::Comma, R::LairArguments});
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
