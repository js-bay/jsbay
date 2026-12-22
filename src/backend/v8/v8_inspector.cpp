#include "v8_bridge.h"
#include "v8_compat.h"

#include <v8-inspector.h>

#include <algorithm>
#include <atomic>
#include <cassert>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <cstring>
#include <deque>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <thread>
#include <unordered_map>
#include <unordered_set>
#include <vector>

namespace {

constexpr size_t kMaxInboundMessages = 256;
constexpr size_t kMaxTotalInboundMessages = 512;
constexpr size_t kMaxOutboundMessages = 256;
constexpr size_t kMaxTotalOutboundMessages = 512;
constexpr size_t kDefaultMaxOutboundMessageBytes = 64 << 20;
constexpr size_t kDefaultMaxOutboundBacklogBytes = 8 << 20;
constexpr int kContextGroupId = 1;

std::string stringViewToUtf8(const v8_inspector::StringView &view) {
    if (view.length() == 0) return "";
    if (view.is8Bit()) {
        return std::string(reinterpret_cast<const char *>(view.characters8()), view.length());
    }
    const uint16_t *u16 = view.characters16();
    const size_t n = view.length();
    std::string out;
    out.reserve(n * 3);
    for (size_t i = 0; i < n; ++i) {
        uint32_t cp = u16[i];
        if (cp >= 0xD800 && cp <= 0xDBFF && i + 1 < n) {
            const uint32_t low = u16[i + 1];
            if (low >= 0xDC00 && low <= 0xDFFF) {
                cp = 0x10000 + (((cp - 0xD800) << 10) | (low - 0xDC00));
                ++i;
            }
        }
        if (cp < 0x80) {
            out.push_back(static_cast<char>(cp));
        } else if (cp < 0x800) {
            out.push_back(static_cast<char>(0xC0 | (cp >> 6)));
            out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
        } else if (cp < 0x10000) {
            out.push_back(static_cast<char>(0xE0 | (cp >> 12)));
            out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
            out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
        } else {
            out.push_back(static_cast<char>(0xF0 | (cp >> 18)));
            out.push_back(static_cast<char>(0x80 | ((cp >> 12) & 0x3F)));
            out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
            out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
        }
    }
    return out;
}

struct ParsedMessage {
    std::optional<long long> id;
    bool has_result = false;
    std::string method;
    bool valid = true;
};

void copyInfo(void *target, const V8InspectorMessageInfo *info) noexcept {
    auto *out = static_cast<ParsedMessage *>(target);
    try {
        if (info->flags & 1) out->id = info->id;
        out->has_result = (info->flags & 2) != 0;
        if (info->method) out->method.assign(info->method, info->method_len);
    } catch (...) {
        out->valid = false;
    }
}

struct InboundCommand {
    enum class Kind { Message, CloseSession, CloseAll };
    Kind kind = Kind::Message;
    uint64_t session_id = 0;
    std::string json;
    size_t charged_bytes = 0;
    bool is_large = false;
};

struct InboundState {
    size_t bytes = 0;
    size_t messages = 0;
    bool large_message_in_flight = false;
};

struct OutboundMessage {
    uint64_t session_id = 0;
    std::string json;
    std::optional<long long> response_id;
    size_t charged_bytes = 0;
    uint64_t delivery_token = 0;
};

struct OutboundState {
    size_t bytes = 0;
    size_t messages = 0;
    bool large_message_in_flight = false;
    uint64_t large_message_seq = 0;
    size_t large_message_bytes = 0;
};

class InspectorChannel;
class InspectorClient;

struct SessionRecord {
    uint64_t id = 0;
    std::mutex meta_mu;
    bool terminal = false;
    bool terminal_close_sent = false;
    std::unique_ptr<InspectorChannel> channel;
    std::unique_ptr<v8_inspector::V8InspectorSession> session;
};

std::mutex g_live_mu;
std::unordered_set<JsbayV8Inspector *> g_live_inspectors;

}  // namespace

struct JsbayV8Inspector {
    JsbayV8Context *context = nullptr;
    JsbayV8Runtime *rt = nullptr;
    v8::Isolate *isolate = nullptr;
    int32_t instance_id = 0;
    V8InspectorEmitFn emit = nullptr;
    V8InspectorCloseFn close = nullptr;
    V8InspectorEnqueueFn enqueue = nullptr;
    V8InspectorParseFn parse = nullptr;
    void *user_data = nullptr;

    std::unique_ptr<InspectorClient> client;
    std::unique_ptr<v8_inspector::V8Inspector> v8_inspector;

    std::mutex sessions_mu;
    std::unordered_map<uint64_t, std::shared_ptr<SessionRecord>> sessions;

    std::mutex cmd_mu;
    std::condition_variable pause_cv;
    std::deque<InboundCommand> inbox;
    std::unordered_map<uint64_t, InboundState> inbound_sessions;
    size_t inbound_total_messages = 0;
    size_t inbound_total_bytes = 0;
    bool drain_task_queued = false;
    int pause_depth = 0;
    bool quit_pause = false;

    std::mutex outbound_mu;
    std::condition_variable outbound_cv;
    std::deque<OutboundMessage> outbound;
    std::unordered_map<uint64_t, OutboundState> outbound_sessions;
    size_t outbound_total_messages = 0;
    size_t outbound_total_bytes = 0;
    uint64_t outbound_seq = 0;
    uint64_t terminal_generation = 0;
    bool terminal_pending = false;
    bool outbound_open = true;
    std::thread outbound_sender;
    size_t max_outbound_message_bytes = kDefaultMaxOutboundMessageBytes;
    size_t max_outbound_backlog_bytes = kDefaultMaxOutboundBacklogBytes;
    std::atomic<bool> delivery_observed{false};
    std::atomic<bool> closing{false};
    std::atomic<bool> stopped{false};

    JsbayV8Inspector(
        JsbayV8Context *c,
        v8::Isolate *iso,
        int32_t id,
        V8InspectorEmitFn em,
        V8InspectorCloseFn cl,
        V8InspectorEnqueueFn enq,
        V8InspectorParseFn p,
        void *u)
        : context(c), isolate(iso), instance_id(id), emit(em), close(cl), enqueue(enq), parse(p), user_data(u) {
        std::lock_guard<std::mutex> lock(g_live_mu);
        g_live_inspectors.insert(this);
    }
    ~JsbayV8Inspector() {
        std::lock_guard<std::mutex> lock(g_live_mu);
        g_live_inspectors.erase(this);
    }
};

namespace {

std::optional<ParsedMessage> parseJsonInfo(JsbayV8Inspector *insp, const std::string &json) {
    ParsedMessage out;
    if (!insp->parse(json.data(), json.size(), copyInfo, &out) || !out.valid) return std::nullopt;
    return out;
}

void discardOutboundSessionLocked(JsbayV8Inspector *insp, uint64_t session_id) {
    auto st = insp->outbound_sessions.find(session_id);
    if (st == insp->outbound_sessions.end()) return;
    for (auto it = insp->outbound.begin(); it != insp->outbound.end();) {
        if (it->session_id == session_id) {
            if (insp->outbound_total_messages > 0) insp->outbound_total_messages -= 1;
            insp->outbound_total_bytes -= std::min(insp->outbound_total_bytes, it->json.size());
            it = insp->outbound.erase(it);
        } else {
            ++it;
        }
    }
    insp->outbound_total_bytes -= std::min(insp->outbound_total_bytes, st->second.large_message_bytes);
    insp->outbound_sessions.erase(st);
}

void discardOutboundSession(JsbayV8Inspector *insp, uint64_t session_id) {
    std::lock_guard<std::mutex> lock(insp->outbound_mu);
    discardOutboundSessionLocked(insp, session_id);
}

std::optional<uint64_t> takeTerminalSession(JsbayV8Inspector *insp) {
    std::lock_guard<std::mutex> lock(insp->sessions_mu);
    for (const auto &[sid, rec] : insp->sessions) {
        std::lock_guard<std::mutex> mlock(rec->meta_mu);
        if (rec->terminal && !rec->terminal_close_sent) {
            rec->terminal_close_sent = true;
            return sid;
        }
    }
    return std::nullopt;
}

void terminalizeSession(JsbayV8Inspector *insp, uint64_t session_id) {
    std::shared_ptr<SessionRecord> rec;
    {
        std::lock_guard<std::mutex> lock(insp->sessions_mu);
        auto it = insp->sessions.find(session_id);
        if (it == insp->sessions.end()) return;
        rec = it->second;
    }
    {
        std::lock_guard<std::mutex> mlock(rec->meta_mu);
        if (rec->terminal) return;
        rec->terminal = true;
    }
    {
        std::lock_guard<std::mutex> olock(insp->outbound_mu);
        if (!insp->outbound_open) return;
        discardOutboundSessionLocked(insp, session_id);
        ++insp->terminal_generation;
        insp->terminal_pending = true;
    }
    {
        std::lock_guard<std::mutex> clock(insp->cmd_mu);
        for (auto it = insp->inbox.begin(); it != insp->inbox.end();) {
            if (it->kind == InboundCommand::Kind::Message && it->session_id == session_id) {
                if (insp->inbound_total_messages > 0) insp->inbound_total_messages -= 1;
                insp->inbound_total_bytes -= std::min(insp->inbound_total_bytes, it->json.size());
                it = insp->inbox.erase(it);
            } else {
                ++it;
            }
        }
        insp->inbound_sessions.erase(session_id);
    }
    insp->outbound_cv.notify_one();
}

bool enqueueOutbound(JsbayV8Inspector *insp, uint64_t session_id, std::string json, std::optional<long long> response_id, bool is_fallback = false) {
    bool close_session = false;
    try {
        std::lock_guard<std::mutex> lock(insp->outbound_mu);
        if (!insp->outbound_open) return false;
        const size_t max_msg = insp->max_outbound_message_bytes;
        const size_t max_backlog = insp->max_outbound_backlog_bytes;
        const size_t max_total_bytes = std::max(max_msg, max_backlog);
        const size_t total_charge = json.size();
        if (total_charge > max_msg || total_charge > max_total_bytes || insp->outbound_total_messages >= kMaxTotalOutboundMessages || insp->outbound_total_bytes > max_total_bytes - total_charge) {
            close_session = true;
        }
        if (!close_session) {
            auto &st = insp->outbound_sessions[session_id];
            const bool is_large = !is_fallback && total_charge > max_backlog;
            const size_t charged = (is_fallback || is_large) ? 0 : total_charge;
            if (st.messages >= kMaxOutboundMessages || charged > max_backlog || st.bytes > max_backlog - charged) {
                close_session = true;
            } else if (is_large && st.large_message_in_flight) {
                close_session = true;
            } else {
                uint64_t token = 0;
                if (is_large) {
                    if (++insp->outbound_seq == 0) ++insp->outbound_seq;
                    st.large_message_seq = insp->outbound_seq;
                    st.large_message_in_flight = true;
                    token = st.large_message_seq;
                }
                insp->outbound.push_back({session_id, std::move(json), response_id, charged, token});
                st.bytes += charged;
                st.messages += 1;
                insp->outbound_total_bytes += total_charge;
                insp->outbound_total_messages += 1;
                insp->outbound_cv.notify_one();
                return true;
            }
        }
    } catch (...) {
        close_session = true;
    }
    if (close_session) terminalizeSession(insp, session_id);
    return false;
}

void runOutboundSender(JsbayV8Inspector *insp) {
    for (;;) {
        OutboundMessage msg;
        {
            std::unique_lock<std::mutex> lock(insp->outbound_mu);
            insp->outbound_cv.wait(lock, [insp] {
                return !insp->outbound_open || insp->terminal_pending || !insp->outbound.empty();
            });
            if (!insp->outbound_open) return;
            if (insp->terminal_pending) {
                const uint64_t gen = insp->terminal_generation;
                lock.unlock();
                if (const auto sid = takeTerminalSession(insp)) {
                    insp->close(*sid, insp->user_data);
                } else {
                    lock.lock();
                    if (insp->terminal_generation == gen) insp->terminal_pending = false;
                }
                continue;
            }
            msg = std::move(insp->outbound.front());
            insp->outbound.pop_front();
            if (insp->outbound_total_messages > 0) insp->outbound_total_messages -= 1;
            auto st = insp->outbound_sessions.find(msg.session_id);
            if (st != insp->outbound_sessions.end()) {
                st->second.bytes -= msg.charged_bytes;
                st->second.messages -= 1;
                if (msg.delivery_token != 0 && st->second.large_message_seq == msg.delivery_token) {
                    st->second.large_message_bytes = msg.json.size();
                }
            }
        }
        const size_t emitted_bytes = msg.json.size();
        const bool ok = insp->emit(msg.session_id, msg.json.data(), msg.json.size(), msg.delivery_token, insp->user_data);
        if (msg.delivery_token == 0) {
            std::lock_guard<std::mutex> lock(insp->outbound_mu);
            insp->outbound_total_bytes -= std::min(insp->outbound_total_bytes, emitted_bytes);
        } else if (!ok || !insp->delivery_observed.load()) {
            std::lock_guard<std::mutex> lock(insp->outbound_mu);
            auto st = insp->outbound_sessions.find(msg.session_id);
            if (st != insp->outbound_sessions.end() && st->second.large_message_seq == msg.delivery_token) {
                insp->outbound_total_bytes -= std::min(insp->outbound_total_bytes, st->second.large_message_bytes);
                st->second.large_message_bytes = 0;
                st->second.large_message_in_flight = false;
            }
        }
        if (!ok) terminalizeSession(insp, msg.session_id);
    }
}

class InspectorChannel final : public v8_inspector::V8Inspector::Channel {
public:
    InspectorChannel(JsbayV8Inspector *insp, uint64_t sid, std::shared_ptr<SessionRecord> rec)
        : insp_(insp), sid_(sid), rec_(std::move(rec)) {}

    void sendResponse(int, std::unique_ptr<v8_inspector::StringBuffer> message) override {
        sendRaw(message.get());
    }
    void sendNotification(std::unique_ptr<v8_inspector::StringBuffer> message) override {
        sendRaw(message.get());
    }
    void flushProtocolNotifications() override {}

private:
    void sendRaw(v8_inspector::StringBuffer *buf) {
        if (!buf) return;
        std::shared_ptr<SessionRecord> rec = rec_.lock();
        if (!rec) return;
        {
            std::lock_guard<std::mutex> lock(rec->meta_mu);
            if (rec->terminal) return;
        }
        try {
            std::string json = stringViewToUtf8(buf->string());
            const auto parsed = parseJsonInfo(insp_, json);
            if (!parsed) {
                terminalizeSession(insp_, sid_);
                return;
            }
            enqueueOutbound(insp_, sid_, std::move(json), parsed->id);
        } catch (...) {
            terminalizeSession(insp_, sid_);
        }
    }

    JsbayV8Inspector *insp_;
    uint64_t sid_;
    std::weak_ptr<SessionRecord> rec_;
};

void processOneCommand(JsbayV8Inspector *insp, const InboundCommand &cmd) {
    if (cmd.kind == InboundCommand::Kind::Message) {
        std::shared_ptr<SessionRecord> rec;
        {
            std::lock_guard<std::mutex> lock(insp->sessions_mu);
            auto it = insp->sessions.find(cmd.session_id);
            if (it == insp->sessions.end()) return;
            rec = it->second;
        }
        {
            std::lock_guard<std::mutex> mlock(rec->meta_mu);
            if (rec->terminal) return;
        }
        if (!rec->session && insp->v8_inspector) {
            v8::Locker locker(insp->isolate);
            v8::Isolate::Scope iscope(insp->isolate);
            v8::HandleScope hs(insp->isolate);
            rec->session = v8compat::connectInspector(
                insp->v8_inspector.get(),
                kContextGroupId,
                rec->channel.get(),
                v8_inspector::StringView());
        }
        if (!rec->session) return;
        v8::Locker locker(insp->isolate);
        v8::Isolate::Scope iscope(insp->isolate);
        v8::HandleScope hs(insp->isolate);
        v8::Context::Scope cscope(v8_context_local(insp->context));
        v8_inspector::StringView view(reinterpret_cast<const uint8_t *>(cmd.json.data()), cmd.json.size());
        rec->session->dispatchProtocolMessage(view);
    } else if (cmd.kind == InboundCommand::Kind::CloseSession) {
        std::shared_ptr<SessionRecord> rec;
        bool empty_now = false;
        {
            std::lock_guard<std::mutex> lock(insp->sessions_mu);
            auto it = insp->sessions.find(cmd.session_id);
            if (it != insp->sessions.end()) {
                rec = std::move(it->second);
                insp->sessions.erase(it);
            }
            empty_now = insp->sessions.empty();
        }
        if (rec) {
            std::lock_guard<std::mutex> mlock(rec->meta_mu);
            rec->terminal = true;
        }
        discardOutboundSession(insp, cmd.session_id);
        {
            v8::Locker locker(insp->isolate);
            v8::Isolate::Scope iscope(insp->isolate);
            v8::HandleScope hs(insp->isolate);
            if (rec) rec->session.reset();
            rec.reset();
        }
        if (empty_now) {
            std::lock_guard<std::mutex> lock(insp->cmd_mu);
            insp->quit_pause = true;
            insp->pause_cv.notify_all();
        }
    } else if (cmd.kind == InboundCommand::Kind::CloseAll) {
        std::unordered_map<uint64_t, std::shared_ptr<SessionRecord>> drained;
        {
            std::lock_guard<std::mutex> lock(insp->sessions_mu);
            drained.swap(insp->sessions);
        }
        for (const auto &[sid, rec] : drained) {
            {
                std::lock_guard<std::mutex> mlock(rec->meta_mu);
                rec->terminal = true;
            }
            discardOutboundSession(insp, sid);
        }
        {
            v8::Locker locker(insp->isolate);
            v8::Isolate::Scope iscope(insp->isolate);
            v8::HandleScope hs(insp->isolate);
            for (const auto &[sid, rec] : drained) {
                (void)sid;
                if (rec) rec->session.reset();
            }
            drained.clear();
        }
        std::lock_guard<std::mutex> lock(insp->cmd_mu);
        insp->quit_pause = true;
        insp->pause_cv.notify_all();
    }
}

void runDrainTask(void *raw) {
    auto *insp = static_cast<JsbayV8Inspector *>(raw);
    for (;;) {
        InboundCommand cmd;
        {
            std::lock_guard<std::mutex> lock(insp->cmd_mu);
            if (insp->inbox.empty()) {
                insp->drain_task_queued = false;
                return;
            }
            cmd = std::move(insp->inbox.front());
            insp->inbox.pop_front();
            if (cmd.kind == InboundCommand::Kind::Message) {
                if (insp->inbound_total_messages > 0) insp->inbound_total_messages -= 1;
                insp->inbound_total_bytes -= std::min(insp->inbound_total_bytes, cmd.json.size());
                auto it = insp->inbound_sessions.find(cmd.session_id);
                if (it != insp->inbound_sessions.end()) {
                    if (it->second.messages > 0) it->second.messages -= 1;
                    it->second.bytes -= std::min(it->second.bytes, cmd.charged_bytes);
                    if (cmd.is_large) it->second.large_message_in_flight = false;
                }
            }
        }
        processOneCommand(insp, cmd);
    }
}

void cancelDrainTask(void *raw) {
    auto *insp = static_cast<JsbayV8Inspector *>(raw);
    std::lock_guard<std::mutex> lock(insp->cmd_mu);
    insp->inbox.clear();
    insp->inbound_sessions.clear();
    insp->inbound_total_messages = 0;
    insp->inbound_total_bytes = 0;
    insp->drain_task_queued = false;
}

void onIsolateInterrupt(v8::Isolate *, void *raw) {
    auto *insp = static_cast<JsbayV8Inspector *>(raw);
    {
        std::lock_guard<std::mutex> live_lock(g_live_mu);
        if (g_live_inspectors.count(insp) == 0) return;
    }
    if (insp->stopped.load(std::memory_order_acquire) || insp->closing.load(std::memory_order_acquire)) return;
    runDrainTask(insp);
}

class InspectorClient final : public v8_inspector::V8InspectorClient {
public:
    explicit InspectorClient(JsbayV8Inspector *insp) : insp_(insp) {}

    v8::Local<v8::Context> ensureDefaultContextInGroup(int contextGroupId) override {
        if (contextGroupId == kContextGroupId && insp_->context) {
            return v8_context_local(insp_->context);
        }
        return {};
    }

    void runMessageLoopOnPause(int) override {
        auto terminateRequested = [this] {
            return insp_->rt && v8_runtime_is_terminate_requested(insp_->rt);
        };
        int prev_depth = 0;
        {
            std::lock_guard<std::mutex> lock(insp_->cmd_mu);
            if (insp_->stopped || insp_->closing || terminateRequested()) return;
            prev_depth = insp_->pause_depth;
            insp_->pause_depth = prev_depth + 1;
            insp_->quit_pause = false;
        }
        for (;;) {
            InboundCommand cmd;
            {
                std::unique_lock<std::mutex> lock(insp_->cmd_mu);
                insp_->pause_cv.wait(lock, [this, &terminateRequested] {
                    return insp_->quit_pause || insp_->stopped || insp_->closing || terminateRequested() || !insp_->inbox.empty();
                });
                if (insp_->quit_pause || insp_->stopped || insp_->closing || terminateRequested()) {
                    insp_->quit_pause = false;
                    insp_->pause_depth = prev_depth;
                    return;
                }
                cmd = std::move(insp_->inbox.front());
                insp_->inbox.pop_front();
                if (cmd.kind == InboundCommand::Kind::Message) {
                    if (insp_->inbound_total_messages > 0) insp_->inbound_total_messages -= 1;
                    insp_->inbound_total_bytes -= std::min(insp_->inbound_total_bytes, cmd.json.size());
                    auto it = insp_->inbound_sessions.find(cmd.session_id);
                    if (it != insp_->inbound_sessions.end()) {
                        if (it->second.messages > 0) it->second.messages -= 1;
                        it->second.bytes -= std::min(it->second.bytes, cmd.charged_bytes);
                        if (cmd.is_large) it->second.large_message_in_flight = false;
                    }
                }
            }
            processOneCommand(insp_, cmd);
        }
    }

    void quitMessageLoopOnPause() override {
        std::lock_guard<std::mutex> lock(insp_->cmd_mu);
        insp_->quit_pause = true;
        insp_->pause_cv.notify_all();
    }

    double currentTimeMS() override {
        return std::chrono::duration<double, std::milli>(
                   std::chrono::system_clock::now().time_since_epoch())
            .count();
    }

private:
    JsbayV8Inspector *insp_;
};

void forwardConsoleToInspector(JsbayV8Inspector *insp, JsbayV8Context *c, const V8Value *args, size_t argc, int level) {
    if (!insp || !insp->v8_inspector || !c) return;
    v8::Isolate *isolate = insp->isolate;
    v8::Locker locker(isolate);
    v8::Isolate::Scope iscope(isolate);
    v8::HandleScope hs(isolate);
    v8::Local<v8::Context> ctx = v8_context_local(c);
    v8::Context::Scope cscope(ctx);

    v8::Local<v8::Object> v8_console = v8_context_pristine_console(c);
    if (v8_console.IsEmpty()) return;

    const char *method = "log";
    const char *cdp_type = "log";
    if (level == 1) {
        method = "info";
        cdp_type = "info";
    } else if (level == 2) {
        method = "warn";
        cdp_type = "warning";
    } else if (level == 3) {
        method = "error";
        cdp_type = "error";
    }

    if (argc == 0) {
        char buf[256];
        const double ts = insp->client ? insp->client->currentTimeMS() : 0.0;
        const int n = std::snprintf(
            buf,
            sizeof(buf),
            "{\"method\":\"Runtime.consoleAPICalled\",\"params\":{\"type\":\"%s\",\"args\":[],\"executionContextId\":1,\"timestamp\":%.3f}}",
            cdp_type,
            ts);
        if (n > 0 && static_cast<size_t>(n) < sizeof(buf)) {
            try {
                std::vector<uint64_t> active_sids;
                {
                    std::lock_guard<std::mutex> lock(insp->sessions_mu);
                    if (!insp->stopped.load(std::memory_order_acquire) && !insp->closing.load(std::memory_order_acquire)) {
                        active_sids.reserve(insp->sessions.size());
                        for (const auto &[sid, rec] : insp->sessions) {
                            std::lock_guard<std::mutex> mlock(rec->meta_mu);
                            if (!rec->terminal) active_sids.push_back(sid);
                        }
                    }
                }
                const std::string payload(buf, static_cast<size_t>(n));
                for (uint64_t sid : active_sids) {
                    (void)enqueueOutbound(insp, sid, payload, std::nullopt);
                }
            } catch (...) {
            }
        }
        return;
    }

    v8::Local<v8::String> key = v8::String::NewFromUtf8(isolate, method, v8::NewStringType::kNormal, static_cast<int>(std::strlen(method))).ToLocalChecked();
    v8::Local<v8::Value> fn_val;
    if (!v8_console->Get(ctx, key).ToLocal(&fn_val) || !fn_val->IsFunction()) return;

    v8::Local<v8::Value> stack_vargs[8];
    std::vector<v8::Local<v8::Value>> heap_vargs;
    v8::Local<v8::Value> *vargs_ptr = stack_vargs;
    if (argc > 8) {
        try {
            heap_vargs.resize(argc);
        } catch (...) {
            return;
        }
        vargs_ptr = heap_vargs.data();
    }
    for (size_t i = 0; i < argc; ++i) {
        vargs_ptr[i] = (args && args[i]) ? v8_value_to_local(c, args[i]) : v8::Undefined(isolate).As<v8::Value>();
    }
    v8::TryCatch tc(isolate);
    (void)fn_val.As<v8::Function>()->Call(ctx, v8_console, static_cast<int>(argc), argc > 0 ? vargs_ptr : nullptr);
}

bool scheduleInboxDrain(JsbayV8Inspector *insp) {
    if (insp->pause_depth > 0) {
        insp->pause_cv.notify_all();
        return true;
    }
    if (insp->isolate) {
        // Wake active JS execution via V8's thread-safe isolate interrupt while retaining boundary-task delivery when idle.
        insp->isolate->RequestInterrupt(onIsolateInterrupt, insp);
    }
    if (insp->drain_task_queued) return true;
    insp->drain_task_queued = true;
    if (insp->enqueue(runDrainTask, cancelDrainTask, insp, insp->user_data)) {
        return true;
    }
    insp->drain_task_queued = false;
    return false;
}

}  // namespace

extern "C" JsbayV8Inspector *v8_inspector_start(
    JsbayV8Context *ctx,
    int32_t instance_id,
    V8InspectorEmitFn emit,
    V8InspectorCloseFn close,
    V8InspectorEnqueueFn enqueue,
    void *user_data,
    V8InspectorParseFn parse,
    size_t max_message_bytes,
    size_t max_backlog_bytes) {
    if (!ctx || !emit || !close || !enqueue || !parse) return nullptr;
    v8::Isolate *isolate = v8_context_isolate(ctx);
    if (!isolate) return nullptr;

    std::unique_ptr<JsbayV8Inspector> candidate;
    try {
        candidate.reset(new JsbayV8Inspector{
            ctx, isolate, instance_id, emit, close, enqueue, parse, user_data});
    } catch (...) {
        return nullptr;
    }
    auto *insp = candidate.get();
    insp->max_outbound_message_bytes = max_message_bytes != 0 ? max_message_bytes : kDefaultMaxOutboundMessageBytes;
    insp->max_outbound_backlog_bytes = max_backlog_bytes != 0 ? max_backlog_bytes : kDefaultMaxOutboundBacklogBytes;
    insp->rt = v8_context_runtime(ctx);

    try {
        v8::Locker locker(isolate);
        v8::Isolate::Scope iscope(isolate);
        v8::HandleScope hs(isolate);
        v8::Local<v8::Context> local_ctx = v8_context_local(ctx);
        v8::Context::Scope cscope(local_ctx);

        v8::Local<v8::String> console_key = v8::String::NewFromUtf8Literal(isolate, "console");
        v8::Local<v8::Value> jsbay_console;
        const bool had_console = local_ctx->Global()->Get(local_ctx, console_key).ToLocal(&jsbay_console);

        insp->client = std::make_unique<InspectorClient>(insp);
        insp->v8_inspector = v8_inspector::V8Inspector::create(isolate, insp->client.get());
        const char *ctx_name = "jsbay";
        insp->v8_inspector->contextCreated(v8_inspector::V8ContextInfo(
            local_ctx,
            kContextGroupId,
            v8_inspector::StringView(reinterpret_cast<const uint8_t *>(ctx_name), 5)));

        if (had_console && !jsbay_console.IsEmpty() && !jsbay_console->IsUndefined()) {
            (void)local_ctx->Global()->Set(local_ctx, console_key, jsbay_console);
        }
    } catch (...) {
        v8::Locker locker(isolate);
        v8::Isolate::Scope iscope(isolate);
        v8::HandleScope hs(isolate);
        if (insp->v8_inspector) {
            insp->v8_inspector->contextDestroyed(v8_context_local(ctx));
            insp->v8_inspector.reset();
        }
        insp->client.reset();
        return nullptr;
    }

    try {
        insp->outbound_sender = std::thread(runOutboundSender, insp);
    } catch (...) {
        v8::Locker locker(isolate);
        v8::Isolate::Scope iscope(isolate);
        v8::HandleScope hs(isolate);
        if (insp->v8_inspector) {
            insp->v8_inspector->contextDestroyed(v8_context_local(ctx));
            insp->v8_inspector.reset();
        }
        insp->client.reset();
        return nullptr;
    }
    v8_context_set_inspector(ctx, insp);
    v8_context_set_console_forward(ctx, forwardConsoleToInspector);
    return candidate.release();
}

extern "C" bool v8_inspector_session_open(JsbayV8Inspector *insp, uint64_t session_id) {
    if (!insp) return false;
    try {
        std::lock_guard<std::mutex> slock(insp->sessions_mu);
        {
            std::lock_guard<std::mutex> clock(insp->cmd_mu);
            if (insp->stopped || insp->closing) return false;
        }
        if (insp->sessions.count(session_id) != 0) return false;

        auto rec = std::make_shared<SessionRecord>();
        rec->id = session_id;
        rec->channel = std::make_unique<InspectorChannel>(insp, session_id, rec);
        insp->sessions.emplace(session_id, std::move(rec));
        return true;
    } catch (...) {
        return false;
    }
}

extern "C" bool v8_inspector_message(JsbayV8Inspector *insp, uint64_t session_id, const char *json, size_t len) {
    if (!insp || !json) return false;
    try {
        {
            std::lock_guard<std::mutex> lock(insp->sessions_mu);
            {
                std::lock_guard<std::mutex> clock(insp->cmd_mu);
                if (insp->stopped || insp->closing) return false;
            }
            auto it = insp->sessions.find(session_id);
            if (it == insp->sessions.end()) return false;
            std::lock_guard<std::mutex> mlock(it->second->meta_mu);
            if (it->second->terminal) return false;
        }

        bool close_session = false;
        {
            std::lock_guard<std::mutex> lock(insp->cmd_mu);
            if (insp->stopped || insp->closing) return false;
            const size_t max_msg = insp->max_outbound_message_bytes;
            const size_t max_backlog = insp->max_outbound_backlog_bytes;
            const size_t max_total_bytes = std::max(max_msg, max_backlog);
            if (len > max_msg || len > max_total_bytes || insp->inbound_total_messages >= kMaxTotalInboundMessages || insp->inbound_total_bytes > max_total_bytes - len) {
                close_session = true;
            } else {
                auto &st = insp->inbound_sessions[session_id];
                const bool is_large = len > max_backlog;
                const size_t charged = is_large ? 0 : len;
                if (st.messages >= kMaxInboundMessages || charged > max_backlog || st.bytes > max_backlog - charged) {
                    close_session = true;
                } else if (is_large && st.large_message_in_flight) {
                    close_session = true;
                } else {
                    insp->inbox.push_back({InboundCommand::Kind::Message, session_id, std::string(json, len), charged, is_large});
                    if (!scheduleInboxDrain(insp)) {
                        insp->inbox.pop_back();
                        close_session = true;
                    } else {
                        st.messages += 1;
                        st.bytes += charged;
                        if (is_large) st.large_message_in_flight = true;
                        insp->inbound_total_messages += 1;
                        insp->inbound_total_bytes += len;
                    }
                }
            }
        }
        if (close_session) {
            terminalizeSession(insp, session_id);
            return true;
        }
        return true;
    } catch (...) {
        return false;
    }
}

extern "C" void v8_inspector_session_close(JsbayV8Inspector *insp, uint64_t session_id) {
    if (!insp) return;
    bool empty_now = false;
    try {
        std::shared_ptr<SessionRecord> rec;
        {
            std::lock_guard<std::mutex> lock(insp->sessions_mu);
            auto it = insp->sessions.find(session_id);
            if (it == insp->sessions.end()) return;
            rec = it->second;
            empty_now = insp->sessions.size() == 1;
        }
        {
            std::lock_guard<std::mutex> mlock(rec->meta_mu);
            rec->terminal = true;
        }
        discardOutboundSession(insp, session_id);
        std::lock_guard<std::mutex> lock(insp->cmd_mu);
        if (insp->stopped) return;
        if (empty_now && insp->pause_depth > 0) insp->quit_pause = true;
        insp->inbox.push_back({InboundCommand::Kind::CloseSession, session_id, {}});
        if (!scheduleInboxDrain(insp)) {
            insp->inbox.pop_back();
            insp->pause_cv.notify_all();
        }
    } catch (...) {
        if (empty_now) {
            std::lock_guard<std::mutex> lock(insp->cmd_mu);
            if (insp->pause_depth > 0) insp->quit_pause = true;
            insp->pause_cv.notify_all();
        }
    }
}

extern "C" void v8_inspector_close_sessions(JsbayV8Inspector *insp) {
    if (!insp) return;
    try {
        {
            std::lock_guard<std::mutex> lock(insp->sessions_mu);
            for (const auto &[sid, rec] : insp->sessions) {
                std::lock_guard<std::mutex> mlock(rec->meta_mu);
                rec->terminal = true;
                discardOutboundSession(insp, sid);
            }
        }
        std::lock_guard<std::mutex> lock(insp->cmd_mu);
        if (insp->stopped || insp->closing) return;
        insp->closing = true;
        insp->quit_pause = true;
        insp->inbox.push_back({InboundCommand::Kind::CloseAll, 0, {}});
        if (!scheduleInboxDrain(insp)) {
            insp->inbox.pop_back();
        }
        insp->pause_cv.notify_all();
    } catch (...) {
        std::lock_guard<std::mutex> lock(insp->cmd_mu);
        insp->closing = true;
        insp->quit_pause = true;
        insp->pause_cv.notify_all();
    }
}

void v8_inspector_wake_pause(JsbayV8Inspector *insp) {
    if (!insp) return;
    std::lock_guard<std::mutex> lock(insp->cmd_mu);
    insp->pause_cv.notify_all();
}

extern "C" void v8_inspector_stop(JsbayV8Inspector *insp) {
    if (!insp) return;
    v8_inspector_close_sessions(insp);
    {
        std::lock_guard<std::mutex> lock(insp->cmd_mu);
        insp->stopped = true;
        insp->quit_pause = true;
        insp->inbox.clear();
        insp->inbound_sessions.clear();
        insp->inbound_total_messages = 0;
        insp->inbound_total_bytes = 0;
    }
    insp->pause_cv.notify_all();
    {
        std::lock_guard<std::mutex> lock(insp->outbound_mu);
        insp->outbound_open = false;
        insp->outbound.clear();
        insp->outbound_sessions.clear();
        insp->outbound_total_messages = 0;
        insp->outbound_total_bytes = 0;
    }
    insp->outbound_cv.notify_all();
    if (insp->outbound_sender.joinable()) {
        assert(insp->outbound_sender.get_id() != std::this_thread::get_id());
        insp->outbound_sender.join();
    }
    {
        v8::Locker locker(insp->isolate);
        v8::Isolate::Scope iscope(insp->isolate);
        v8::HandleScope hs(insp->isolate);
        {
            std::unordered_map<uint64_t, std::shared_ptr<SessionRecord>> remaining;
            {
                std::lock_guard<std::mutex> lock(insp->sessions_mu);
                remaining.swap(insp->sessions);
            }
            for (const auto &[sid, rec] : remaining) {
                (void)sid;
                if (rec) rec->session.reset();
            }
        }
        if (insp->v8_inspector && insp->context) {
            insp->v8_inspector->contextDestroyed(v8_context_local(insp->context));
        }
        insp->v8_inspector.reset();
        insp->client.reset();
    }
    v8_context_set_console_forward(insp->context, nullptr);
    v8_context_set_inspector(insp->context, nullptr);
    delete insp;
}

extern "C" void jsbay_v8_inspector_delivery_complete(JsbayV8Inspector *insp, uint64_t session_id, uint64_t delivery_token) {
    if (!insp || delivery_token == 0) return;
    std::lock_guard<std::mutex> live_lock(g_live_mu);
    if (g_live_inspectors.count(insp) == 0) return;
    std::lock_guard<std::mutex> lock(insp->outbound_mu);
    auto st = insp->outbound_sessions.find(session_id);
    if (st != insp->outbound_sessions.end() && st->second.large_message_seq == delivery_token) {
        insp->outbound_total_bytes -= std::min(insp->outbound_total_bytes, st->second.large_message_bytes);
        st->second.large_message_bytes = 0;
        st->second.large_message_in_flight = false;
    }
}

extern "C" void jsbay_v8_inspector_set_delivery_observer(JsbayV8Inspector *insp, bool observed) {
    if (!insp) return;
    insp->delivery_observed.store(observed);
}
