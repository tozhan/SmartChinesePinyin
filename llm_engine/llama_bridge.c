/*
 * Minimal ABI-safe C bridge around official llama.cpp (`libllama.1.dylib`) for
 * SmartChinesePinyin's offline Intel (x86_64) local LLM prediction daemon.
 *
 * Compiled directly against the matching llama.cpp `llama.h` header so struct
 * layout/alignment is 100% compiler-verified with zero fragile ctypes structs.
 */

#include "llama.h"

#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>

typedef struct {
    struct llama_model * model;
    struct llama_context * ctx;
    const struct llama_vocab * vocab;
    int32_t vocab_size;
    int32_t n_ctx;
    int32_t n_seq_max;
} sp_llama_handle;

static void sp_quiet_log_cb(enum ggml_log_level level, const char * text, void * user_data) {
    (void)user_data;
    if (level == GGML_LOG_LEVEL_ERROR && text != NULL) {
        fprintf(stderr, "[llama] %s", text);
    }
}

void * sp_llama_load(const char * gguf_path, int32_t n_ctx, int32_t n_threads, int32_t n_seq_max) {
    if (!gguf_path) return NULL;

    llama_log_set(sp_quiet_log_cb, NULL);
    llama_backend_init();

    struct llama_model_params mparams = llama_model_default_params();
    mparams.n_gpu_layers = 0; // Pure CPU + Apple Accelerate BLAS on Intel MacBook

    struct llama_model * model = llama_model_load_from_file(gguf_path, mparams);
    if (!model) {
        return NULL;
    }

    struct llama_context_params cparams = llama_context_default_params();
    cparams.n_ctx = (n_ctx > 0) ? (uint32_t)n_ctx : 1024u;
    cparams.n_batch = 512u;
    cparams.n_ubatch = 512u;
    cparams.n_seq_max = (n_seq_max > 0) ? (uint32_t)n_seq_max : 4u;
    cparams.n_threads = (n_threads > 0) ? n_threads : 4;
    cparams.n_threads_batch = cparams.n_threads;
    cparams.no_perf = true;
    cparams.kv_unified = true;
    cparams.offload_kqv = false;

    struct llama_context * ctx = llama_init_from_model(model, cparams);
    if (!ctx) {
        llama_model_free(model);
        return NULL;
    }

    const struct llama_vocab * vocab = llama_model_get_vocab(model);
    if (!vocab) {
        llama_free(ctx);
        llama_model_free(model);
        return NULL;
    }

    sp_llama_handle * h = (sp_llama_handle *)calloc(1, sizeof(sp_llama_handle));
    if (!h) {
        llama_free(ctx);
        llama_model_free(model);
        return NULL;
    }
    h->model = model;
    h->ctx = ctx;
    h->vocab = vocab;
    h->vocab_size = llama_vocab_n_tokens(vocab);
    h->n_ctx = (int32_t)cparams.n_ctx;
    h->n_seq_max = (int32_t)cparams.n_seq_max;
    return h;
}

void sp_llama_free(void * ptr) {
    if (!ptr) return;
    sp_llama_handle * h = (sp_llama_handle *)ptr;
    if (h->ctx) llama_free(h->ctx);
    if (h->model) llama_model_free(h->model);
    free(h);
}

int32_t sp_llama_vocab_size(void * ptr) {
    if (!ptr) return 0;
    return ((sp_llama_handle *)ptr)->vocab_size;
}

int32_t sp_llama_bos_token(void * ptr) {
    if (!ptr) return -1;
    return (int32_t)llama_vocab_bos(((sp_llama_handle *)ptr)->vocab);
}

int32_t sp_llama_eos_token(void * ptr) {
    if (!ptr) return -1;
    return (int32_t)llama_vocab_eos(((sp_llama_handle *)ptr)->vocab);
}

int32_t sp_llama_tokenize(
    void * ptr,
    const char * text,
    int32_t text_len,
    int32_t * out_tokens,
    int32_t max_tokens
) {
    if (!ptr || !text || !out_tokens || max_tokens <= 0) return 0;
    sp_llama_handle * h = (sp_llama_handle *)ptr;
    int32_t n = llama_tokenize(
        h->vocab,
        text,
        text_len,
        (llama_token *)out_tokens,
        max_tokens,
        false,  // add_special = false
        false   // parse_special = false
    );
    return n;
}

int32_t sp_llama_token_to_piece(
    void * ptr,
    int32_t token_id,
    char * buf,
    int32_t buf_len
) {
    if (!ptr || !buf || buf_len <= 0) return 0;
    sp_llama_handle * h = (sp_llama_handle *)ptr;
    return llama_token_to_piece(h->vocab, (llama_token)token_id, buf, buf_len, 0, false);
}

void sp_llama_kv_trim(void * ptr, int32_t seq_id, int32_t pos_from) {
    if (!ptr) return;
    sp_llama_handle * h = (sp_llama_handle *)ptr;
    llama_memory_t mem = llama_get_memory(h->ctx);
    if (mem) {
        llama_memory_seq_rm(mem, (llama_seq_id)seq_id, (llama_pos)pos_from, -1);
    }
}

void sp_llama_kv_clear(void * ptr, int32_t seq_id) {
    if (!ptr) return;
    sp_llama_handle * h = (sp_llama_handle *)ptr;
    llama_memory_t mem = llama_get_memory(h->ctx);
    if (mem) {
        llama_memory_seq_rm(mem, (llama_seq_id)seq_id, -1, -1);
    }
}

/*
 * Decode `n_tokens` on sequence `seq_id` starting at KV position `pos_start`.
 * - If `all_logits == 0`: computes only final token logits and copies `vocab_size` floats to `out_logits`.
 * - If `all_logits != 0`: computes logits for every token and copies `n_tokens * vocab_size` floats to `out_logits`.
 * Returns 0 on success, non-zero on error.
 */
int32_t sp_llama_eval(
    void * ptr,
    int32_t seq_id,
    const int32_t * tokens,
    int32_t n_tokens,
    int32_t pos_start,
    int32_t all_logits,
    float * out_logits
) {
    if (!ptr || !tokens || n_tokens <= 0 || !out_logits) return -1;
    sp_llama_handle * h = (sp_llama_handle *)ptr;

    struct llama_batch batch = llama_batch_init(n_tokens, 0, 1);
    if (!batch.token) return -2;

    batch.n_tokens = n_tokens;
    for (int32_t i = 0; i < n_tokens; ++i) {
        batch.token[i] = (llama_token)tokens[i];
        batch.pos[i] = (llama_pos)(pos_start + i);
        batch.n_seq_id[i] = 1;
        batch.seq_id[i][0] = (llama_seq_id)seq_id;
        batch.logits[i] = (all_logits || i == n_tokens - 1) ? 1 : 0;
    }

    int32_t rc = llama_decode(h->ctx, batch);
    if (rc != 0) {
        llama_batch_free(batch);
        return rc;
    }

    size_t row_bytes = (size_t)h->vocab_size * sizeof(float);
    if (all_logits) {
        for (int32_t i = 0; i < n_tokens; ++i) {
            float * src = llama_get_logits_ith(h->ctx, i);
            if (!src) {
                llama_batch_free(batch);
                return -3;
            }
            memcpy(out_logits + ((size_t)i * (size_t)h->vocab_size), src, row_bytes);
        }
    } else {
        float * src = llama_get_logits_ith(h->ctx, n_tokens - 1);
        if (!src) {
            llama_batch_free(batch);
            return -3;
        }
        memcpy(out_logits, src, row_bytes);
    }

    llama_batch_free(batch);
    return 0;
}
