#include "WhiskerFlowCleanupSupport.h"
#include <llama/llama.h>
#include <atomic>
#include <algorithm>
#include <chrono>
#include <cstring>
#include <mutex>
#include <string>
#include <vector>
#include <mach/mach.h>
#include <sys/sysctl.h>
#include <malloc/malloc.h>

using clock_type = std::chrono::steady_clock;
wf_cleanup_memory wf_cleanup_memory_state(void) {
    int pressure = 1;
    size_t size = sizeof(pressure);
    if (sysctlbyname("kern.memorystatus_vm_pressure_level", &pressure, &size, nullptr, 0) != 0) return {0, 4};
    vm_statistics64_data_t vm{};
    mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
    auto host = mach_host_self();
    auto result = host_statistics64(host, HOST_VM_INFO64, reinterpret_cast<host_info64_t>(&vm), &count);
    mach_port_deallocate(mach_task_self(), host);
    if (result != KERN_SUCCESS) return {0, 4};
    // Estimate headroom from free, inactive and speculative pages. Admission
    // also reserves space for context allocations and other applications.
    uint64_t available = (uint64_t(vm.free_count) + vm.inactive_count + vm.speculative_count) * vm_kernel_page_size;
    return {available, pressure};
}
int wf_cleanup_can_load(uint64_t required_bytes, uint64_t available_bytes, int pressure, int foreground) {
    // Warning is an instruction to release idle resources, not a blanket ban
    // on bounded foreground work. Critical pressure always stops inference.
    if (pressure != 1 && !(pressure == 2 && foreground)) return 0;
    const uint64_t reserve = 1024ULL * 1024ULL * 1024ULL;
    return available_bytes >= reserve && required_bytes <= available_bytes - reserve;
}
int wf_cleanup_has_headroom(uint64_t required_bytes, int foreground) {
    auto memory = wf_cleanup_memory_state();
    return wf_cleanup_can_load(required_bytes, memory.available_bytes, memory.pressure, foreground);
}
struct wf_cleanup_control {
    std::atomic<bool> cancelled{false};
    std::atomic<int64_t> next_memory_check{0};
    clock_type::time_point deadline;
};
struct wf_cleanup_model {
    llama_model *model;
    llama_context *context;
    // The fixed instructions every rewrite starts from. Their state is decoded
    // once and kept, so a dictation only pays for its own words.
    std::string prefix;
    int prefix_count = 0;
    std::vector<uint8_t> prefix_state;
    bool prefix_live = false;
};
static bool abort_cleanup(void *data) {
    auto *control = static_cast<wf_cleanup_control *>(data);
    auto now = clock_type::now();
    if (control->cancelled.load() || now >= control->deadline) return true;
    const auto ticks = std::chrono::duration_cast<std::chrono::nanoseconds>(now.time_since_epoch()).count();
    auto next = control->next_memory_check.load();
    if (ticks >= next && control->next_memory_check.compare_exchange_strong(next, ticks + 100000000)) {
        auto memory = wf_cleanup_memory_state();
        if (memory.pressure == 4 || memory.available_bytes < 512ULL * 1024ULL * 1024ULL) {
            control->cancelled.store(true);
            return true;
        }
    }
    return false;
}
wf_cleanup_control *wf_cleanup_control_create(void) { return new wf_cleanup_control; }
void wf_cleanup_control_cancel(wf_cleanup_control *control) { control->cancelled.store(true); }
void wf_cleanup_control_free(wf_cleanup_control *control) { delete control; }

wf_cleanup_model *wf_cleanup_load(const char *path, int threads, wf_cleanup_control *control) {
    static std::once_flag initialized;
    std::call_once(initialized, [] {
        // The residency-set path runs a 200 Hz keep-alive loop. This supported
        // Metal fallback leaves residency to the driver and has no idle poller.
        setenv("GGML_METAL_NO_RESIDENCY", "1", 1);
        // Runtime messages contain filesystem paths and prompt fragments in
        // some failure modes. Our caller reports bounded outcomes instead.
        llama_log_set([](ggml_log_level, const char *, void *) {}, nullptr);
        ggml_log_set([](ggml_log_level, const char *, void *) {}, nullptr);
        llama_backend_init();
    });
    auto parameters = llama_model_default_params();
    parameters.n_gpu_layers = 99;
    parameters.load_mode = LLAMA_LOAD_MODE_MMAP;
    control->deadline = clock_type::now() + std::chrono::seconds(15);
    parameters.progress_callback = [](float, void *data) { return !abort_cleanup(data); };
    parameters.progress_callback_user_data = control;
    auto *model = llama_model_load_from_file(path, parameters);
    if (!model) return nullptr;
    auto context_parameters = llama_context_default_params();
    context_parameters.n_ctx = 4096;
    context_parameters.n_batch = 256;
    context_parameters.n_ubatch = 256;
    context_parameters.n_threads = threads;
    context_parameters.n_threads_batch = threads;
    context_parameters.offload_kqv = true;
    context_parameters.no_perf = true;
    auto *context = llama_init_from_model(model, context_parameters);
    if (!context) { llama_model_free(model); return nullptr; }
    llama_set_abort_callback(context, abort_cleanup, control);
    // Pay Metal pipeline setup while the user is speaking, then erase the KV.
    llama_token token = llama_vocab_bos(llama_model_get_vocab(model));
    if (llama_decode(context, llama_batch_get_one(&token, 1)) != 0) {
        llama_free(context); llama_model_free(model); return nullptr;
    }
    llama_memory_clear(llama_get_memory(context), true);
    llama_set_abort_callback(context, nullptr, nullptr);
    auto *loaded = new wf_cleanup_model;
    loaded->model = model;
    loaded->context = context;
    return loaded;
}
void wf_cleanup_free(wf_cleanup_model *model) {
    if (!model) return;
    llama_free(model->context);
    llama_model_free(model->model);
    delete model;
    // The tokenizer allocates many small objects. Return cached free heap pages
    // too, rather than retain them throughout the idle period.
    malloc_zone_pressure_relief(nullptr, 0);
}
int wf_cleanup_generate(wf_cleanup_model *model, const char *prompt, char *output,
                        int capacity, int max_tokens, double seconds, wf_cleanup_control *control) {
    auto *ctx = model->context;
    auto *vocab = llama_model_get_vocab(model->model);
    control->deadline = clock_type::now() + std::chrono::milliseconds(static_cast<int>(seconds * 1000));
    llama_set_abort_callback(ctx, abort_cleanup, control);
    llama_memory_clear(llama_get_memory(ctx), true);
    model->prefix_live = false;
    output[0] = '\0';
    int result = 2;
    int used = 0;
    const int needed = -llama_tokenize(vocab, prompt, static_cast<int>(strlen(prompt)), nullptr, 0, true, true);
    if (needed <= 0 || needed + max_tokens > static_cast<int>(llama_n_ctx(ctx))) {
        llama_set_abort_callback(ctx, nullptr, nullptr); return 2;
    }
    std::vector<llama_token> tokens(needed);
    const int count = llama_tokenize(vocab, prompt, static_cast<int>(strlen(prompt)), tokens.data(), needed, true, true);
    auto *sampler = llama_sampler_init_greedy();
    for (int offset = 0; offset < count;) {
        if (abort_cleanup(control)) { result = 1; goto done; }
        int batch_size = std::min(256, count - offset);
        if (llama_decode(ctx, llama_batch_get_one(tokens.data() + offset, batch_size)) != 0) {
            result = abort_cleanup(control) ? 1 : 2; goto done;
        }
        offset += batch_size;
    }
    for (int index = 0; index < max_tokens; ++index) {
        if (abort_cleanup(control)) { result = 1; break; }
        llama_token token = llama_sampler_sample(sampler, ctx, -1);
        if (llama_vocab_is_eog(vocab, token)) { result = 0; break; }
        char piece[512];
        const int size = llama_token_to_piece(vocab, token, piece, sizeof(piece), 0, false);
        if (size < 0 || used + size >= capacity) break;
        memcpy(output + used, piece, size);
        used += size;
        output[used] = '\0';
        if (llama_decode(ctx, llama_batch_get_one(&token, 1)) != 0) {
            result = abort_cleanup(control) ? 1 : 2; break;
        }
    }
done:
    llama_sampler_free(sampler);
    llama_memory_clear(llama_get_memory(ctx), true);
    llama_set_abort_callback(ctx, nullptr, nullptr);
    return result;
}

static std::vector<llama_token> tokenize(const llama_vocab *vocab, const char *text, bool start) {
    const int length = static_cast<int>(strlen(text));
    const int needed = -llama_tokenize(vocab, text, length, nullptr, 0, start, true);
    std::vector<llama_token> tokens(std::max(0, needed));
    if (needed > 0) llama_tokenize(vocab, text, length, tokens.data(), needed, start, true);
    return tokens;
}
static const int batch_limit = 256;
/// Decodes at explicit positions. `every` asks for a prediction after each token
/// (to check a draft) rather than only after the last one.
static bool decode_at(llama_context *ctx, llama_batch &batch, const llama_token *tokens, int count, int position, bool every) {
    batch.n_tokens = count;
    for (int i = 0; i < count; ++i) {
        batch.token[i] = tokens[i];
        batch.pos[i] = position + i;
        batch.n_seq_id[i] = 1;
        batch.seq_id[i][0] = 0;
        batch.logits[i] = every || i == count - 1;
    }
    return llama_decode(ctx, batch) == 0;
}
static bool decode_all(llama_context *ctx, llama_batch &batch, const std::vector<llama_token> &tokens, int position, wf_cleanup_control *control) {
    const int count = static_cast<int>(tokens.size());
    for (int offset = 0; offset < count; offset += batch_limit) {
        if (abort_cleanup(control)) return false;
        if (!decode_at(ctx, batch, tokens.data() + offset, std::min(batch_limit, count - offset), position + offset, false)) return false;
    }
    return true;
}
static llama_token most_likely(llama_context *ctx, int index, int vocabulary) {
    const float *logits = llama_get_logits_ith(ctx, index);
    return static_cast<llama_token>(std::max_element(logits, logits + vocabulary) - logits);
}

int wf_cleanup_prepare_prefix(wf_cleanup_model *model, const char *prefix, wf_cleanup_control *control) {
    auto *ctx = model->context;
    auto *memory = llama_get_memory(ctx);
    if (model->prefix_count > 0 && model->prefix == prefix) {
        if (model->prefix_live) return 0;
        llama_memory_clear(memory, true);
        model->prefix_live = llama_state_seq_set_data(ctx, model->prefix_state.data(), model->prefix_state.size(), 0) > 0;
        if (model->prefix_live) return 0;
    }
    model->prefix_count = 0;
    model->prefix_live = false;
    llama_memory_clear(memory, true);
    const auto tokens = tokenize(llama_model_get_vocab(model->model), prefix, true);
    if (tokens.empty() || tokens.size() * 2 > llama_n_ctx(ctx)) return 2;
    control->deadline = clock_type::now() + std::chrono::seconds(10);
    llama_set_abort_callback(ctx, abort_cleanup, control);
    auto batch = llama_batch_init(batch_limit, 0, 1);
    const bool decoded = decode_all(ctx, batch, tokens, 0, control);
    llama_batch_free(batch);
    llama_set_abort_callback(ctx, nullptr, nullptr);
    if (!decoded) { llama_memory_clear(memory, true); return 1; }
    model->prefix_state.resize(llama_state_seq_get_size(ctx, 0));
    llama_state_seq_get_data(ctx, model->prefix_state.data(), model->prefix_state.size(), 0);
    model->prefix = prefix;
    model->prefix_count = static_cast<int>(tokens.size());
    model->prefix_live = true;
    return 0;
}

int wf_cleanup_rewrite(wf_cleanup_model *model, const char *prefix, const char *text, const char *suffix,
                       char *output, int capacity, double seconds, wf_cleanup_control *control) {
    output[0] = '\0';
    const auto deadline = clock_type::now() + std::chrono::milliseconds(static_cast<int>(seconds * 1000));
    const int prepared = wf_cleanup_prepare_prefix(model, prefix, control);
    if (prepared != 0) return prepared;
    auto *ctx = model->context;
    auto *memory = llama_get_memory(ctx);
    auto *vocab = llama_model_get_vocab(model->model);
    const int vocabulary = llama_vocab_n_tokens(vocab);
    const auto source = tokenize(vocab, text, false);
    const auto request = tokenize(vocab, (std::string(text) + suffix).c_str(), false);
    const int limit = static_cast<int>(source.size() + source.size() / 4) + 24;
    int position = model->prefix_count;
    if (source.empty() || position + static_cast<int>(request.size()) + limit + 64 > static_cast<int>(llama_n_ctx(ctx))) return 2;

    control->deadline = deadline;
    llama_set_abort_callback(ctx, abort_cleanup, control);
    // Checking 64 drafted words costs about the same as writing one, so nearly
    // the whole answer is read off the transcript and only edits are written.
    const int draft_limit = 64;
    auto batch = llama_batch_init(batch_limit, 0, 1);
    int result = 2, used = 0, written = 0;
    size_t cursor = 0;
    std::vector<llama_token> answer;
    if (!decode_all(ctx, batch, request, position, control)) { result = abort_cleanup(control) ? 1 : 2; }
    else {
        position += static_cast<int>(request.size());
        llama_token next = most_likely(ctx, -1, vocabulary);
        auto write = [&](llama_token token) {
            char piece[512];
            const int size = llama_token_to_piece(vocab, token, piece, sizeof(piece), 0, false);
            if (size < 0 || used + size >= capacity) return false;
            memcpy(output + used, piece, size);
            used += size;
            output[used] = '\0';
            answer.push_back(token);
            return ++written < limit;
        };
        while (true) {
            if (llama_vocab_is_eog(vocab, next)) { result = 0; break; }
            if (abort_cleanup(control)) { result = 1; break; }
            if (!write(next)) break;
            // Find where the transcript carries on from what was just written:
            // the longest nearby match, then the closest one.
            size_t match = std::string::npos;
            int match_length = 0;
            const auto distance = [&](size_t index) { return index > cursor ? index - cursor : cursor - index; };
            for (size_t i = cursor > 6 ? cursor - 6 : 0; i < std::min(source.size(), cursor + 24); ++i) {
                if (source[i] != next) continue;
                int length = 1;
                while (length < 4 && i >= static_cast<size_t>(length) && answer.size() > static_cast<size_t>(length)
                       && source[i - length] == answer[answer.size() - 1 - length]) ++length;
                if (length > match_length || (length == match_length && distance(i) < distance(match))) { match = i; match_length = length; }
            }
            cursor = (match == std::string::npos ? cursor : match) + 1;
            std::vector<llama_token> draft{next};
            for (size_t i = cursor; i < source.size() && draft.size() <= draft_limit; ++i) draft.push_back(source[i]);
            if (!decode_at(ctx, batch, draft.data(), static_cast<int>(draft.size()), position, true)) {
                result = abort_cleanup(control) ? 1 : 2; break;
            }
            size_t agreed = 0;
            bool room = true;
            while (true) {
                next = most_likely(ctx, static_cast<int>(agreed), vocabulary);
                if (agreed + 1 >= draft.size() || next != draft[agreed + 1]) break;
                ++agreed;
                if (!(room = write(next))) break;
            }
            if (!room) break;
            cursor += agreed;
            position += static_cast<int>(agreed) + 1;
            if (agreed + 1 < draft.size()) llama_memory_seq_rm(memory, 0, position, -1);
        }
    }
    llama_batch_free(batch);
    llama_set_abort_callback(ctx, nullptr, nullptr);
    // Roll back to the instructions, ready for the next dictation. Nothing of
    // this transcript stays in the model's memory.
    model->prefix_live = result != 2 && llama_memory_seq_rm(memory, 0, model->prefix_count, -1);
    if (!model->prefix_live) llama_memory_clear(memory, true);
    return result;
}
