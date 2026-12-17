#include "predict.hpp"
#include "repair.hpp"
#include <deque>

namespace air4::syntax {
namespace {
// The worklist contains parser continuations, not edited copies of the
// file. Cost is one per punctuation insertion/deletion/replacement. A
// candidate is not a repair until the real lexer and parser accept it.
struct State {
    Prediction prefix;
    size_t token;
    vector<Fix> edits;
};

class Search {
    const Snapshot& doc;
    std::deque<State> queue;
    size_t visited = 0;
    size_t transitions = 0;
    size_t solutions = 0;
    static constexpr size_t states = 128;
    static constexpr size_t max_tokens = 65536;
    static constexpr size_t max_solutions = 12;
    static constexpr size_t max_cost = 4;
    size_t best = max_cost;
    bool stopped = false;

    bool advance(State& state) {
        // Shift a maximal valid run. Save just the start stack, since an
        // unsuccessful expansion can pop nullable symbols. Replay up to
        // the mismatch on failure to restore the unexpanded choice point.
        auto checkpoint = state.prefix;
        size_t start = state.token;
        while (state.token + 1 < doc.tokens().size()) {
            if (++transitions > max_tokens) {
                stopped = true;
                return false;
            }
            auto i = state.token;
            const auto& token = doc.tokens()[i];
            if (!state.prefix.accept(token.tag, doc.lexeme(i))) {
                state.prefix = std::move(checkpoint);
                for (size_t j = start; j < i; ++j) {
                    if (!state.prefix.accept(doc.tokens()[j].tag, doc.lexeme(j)))
                        throw std::logic_error("unstable repair prefix");
                }
                return false;
            }
            ++state.token;
        }
        return state.prefix.complete();
    }

    void schedule(State&& state) {
        if (queue.size() + visited >= states) {
            stopped = true;
            return;
        }
        queue.push_back(std::move(state));
    }

    size_t insertion(const State& state) const {
        size_t i = state.token;
        while (i && trivia(doc.tokens()[i - 1].tag))
            --i;
        // Inserting at the end of the preceding significant token keeps
        // punctuation outside trailing line comments, including at EOF.
        auto offset = i ? doc.tokens()[i - 1].span.end : 0;
        if (!state.edits.empty())
            offset = std::max(offset, state.edits.back().span.end);
        return offset;
    }

    void remove(const State& parent, Token found) {
        if (!parent.edits.empty()) {
            auto& last = parent.edits.back();
            // Don't insert then delete when a single replacement covers both.
            if (last.span.empty())
                return;
        }
        State pending = parent;
        pending.edits.push_back({found.span, ""});
        ++pending.token;
        schedule(std::move(pending));
    }

    void supply(const State& parent, Expectation choice, bool replace) {
        auto found = doc.tokens()[parent.token];
        auto word = choice.literal();
        if (word.empty())
            return;
        if (replace && found.tag == choice.tag)
            return;
        State pending = parent;
        if (!pending.prefix.accept(choice.tag, word))
            return;
        if (replace) {
            pending.edits.push_back({found.span, string(word)});
            ++pending.token;
        } else {
            auto pos = insertion(parent);
            pending.edits.push_back({{pos, pos}, string(word)});
        }
        schedule(std::move(pending));
    }

    void expand(const State& state) {
        const auto& found = doc.tokens()[state.token];
        bool disposable = punctuation_only(found.tag);
        if (disposable)
            remove(state, found);
        for (auto choice : state.prefix.expected()) {
            if (stopped)
                return;
            if (!punctuation_only(choice.tag))
                continue;
            if (disposable)
                supply(state, choice, true);
            supply(state, choice, false);
        }
    }

  public:
    explicit Search(const Snapshot& input) : doc(input) {}

    template <class Validate> bool run(Validate validate) {
        auto start = predict(doc, doc.tokens().size() - 1);
        if (!start.blocked)
            return false;
        schedule({std::move(start.state), start.stop, {}});
        while (!queue.empty() && !stopped) {
            auto current = std::move(queue.front());
            queue.pop_front();
            ++visited;
            auto cost = current.edits.size();
            if (cost > best)
                break;
            if (advance(current)) {
                if (++solutions > max_solutions)
                    return true;
                if (validate(Proposal{std::move(current.edits), "punctuation-search"}))
                    best = cost;
                continue;
            }
            if (stopped || cost >= best)
                continue;
            if (cost < max_cost)
                expand(current);
        }
        return stopped;
    }
};
} // namespace

void Repair::search() {
    auto exhausted = Search(doc).run([&](Proposal p) { return try_plan(std::move(p)); });
    limited |= exhausted;
}
} // namespace air4::syntax
