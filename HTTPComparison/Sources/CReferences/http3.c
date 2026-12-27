// nghttp3's connection, given a server's streams as HTTPBytes' client is: no QUIC. What it writes is counted, dropped, and acknowledged.

#define COPY_NOTHING NGHTTP3_NV_FLAG_NO_COPY_NAME | NGHTTP3_NV_FLAG_NO_COPY_VALUE
#include "connections.h"
#include "nghttp3/nghttp3.h"

typedef struct {
    nghttp3_conn *connection;
    const http3_script *script;
    int64_t next_stream;
    uint64_t total;
    size_t to_send, sent;
    int ended;
} nghttp3_client;

static int on_header(nghttp3_conn *connection, int64_t stream, int32_t token, nghttp3_rcbuf *name, nghttp3_rcbuf *value, uint8_t flags, void *user,
                     void *stream_user) {
    (void)connection, (void)stream, (void)token, (void)flags, (void)stream_user;
    nghttp3_vec n = nghttp3_rcbuf_get_buf(name), v = nghttp3_rcbuf_get_buf(value);
    ((nghttp3_client *)user)->total += field_weight(n.base, v.base, v.len);
    return 0;
}

static int on_data(nghttp3_conn *connection, int64_t stream, const uint8_t *data, size_t length, void *user, void *stream_user) {
    (void)connection, (void)stream, (void)data, (void)stream_user;
    ((nghttp3_client *)user)->total += length;
    return 0;
}

static int on_end(nghttp3_conn *connection, int64_t stream, void *user, void *stream_user) {
    (void)connection, (void)stream, (void)stream_user;
    ((nghttp3_client *)user)->ended = 1;
    return 0;
}

static nghttp3_ssize read_body(nghttp3_conn *connection, int64_t stream, nghttp3_vec *vectors, size_t count, uint32_t *flags, void *user,
                               void *stream_user) {
    static uint8_t body[FRAME];
    (void)connection, (void)stream, (void)count, (void)stream_user;
    nghttp3_client *client = user;
    vectors[0] = (nghttp3_vec){ body, FRAME };
    client->to_send -= FRAME;
    client->sent += FRAME;
    if (!client->to_send) *flags = NGHTTP3_DATA_FLAG_EOF;
    return 1;
}

static int flush(nghttp3_client *client) {
    for (;;) {
        nghttp3_vec vectors[16];
        int64_t stream;
        int fin;
        nghttp3_ssize n = nghttp3_conn_writev_stream(client->connection, &stream, &fin, vectors, 16);
        if (n < 0) return 0;
        if (stream == -1) return 1;
        size_t length = nghttp3_vec_len(vectors, (size_t)n);
        if (nghttp3_conn_add_write_offset(client->connection, stream, length) != 0) return 0;
        if (nghttp3_conn_add_ack_offset(client->connection, stream, length) != 0) return 0;
    }
}

static int receive(nghttp3_client *client, int64_t stream, const uint8_t *bytes, size_t count, int fin) {
    return nghttp3_conn_read_stream2(client->connection, stream, bytes, count, fin, 0) >= 0;
}

/// The end of `stream`, both ways: the caller's QUIC says when.
static int finish(nghttp3_client *client, int64_t stream) {
    return nghttp3_conn_close_stream(client->connection, stream, NGHTTP3_H3_NO_ERROR) == 0 && client->ended;
}

void *nghttp3_client_new(const http3_script *script) {
    static const nghttp3_callbacks callbacks = { .recv_header = on_header, .recv_data = on_data, .end_stream = on_end };
    nghttp3_client *client = calloc(1, sizeof *client);
    nghttp3_settings settings;
    nghttp3_settings_default(&settings);
    settings.qpack_max_dtable_capacity = 4096;
    settings.qpack_blocked_streams = 100;
    client->script = script;
    if (nghttp3_conn_client_new(&client->connection, &callbacks, &settings, nghttp3_mem_default(), client) != 0) return NULL;
    if (nghttp3_conn_bind_control_stream(client->connection, 2) != 0 || nghttp3_conn_bind_qpack_streams(client->connection, 6, 10) != 0) return NULL;
    if (!receive(client, 3, script->control, script->control_count, 0)) return NULL;
    if (!receive(client, 7, script->instructions, script->instructions_count, 0) || !flush(client)) return NULL;
    return client;
}

static int64_t submit(nghttp3_client *client, const nghttp3_nv *request, const nghttp3_data_reader *body) {
    int64_t stream = client->next_stream;
    client->next_stream += 4;
    client->ended = 0;
    return nghttp3_conn_submit_request(client->connection, stream, request, 6, body, NULL) == 0 ? stream : -1;
}

uint64_t nghttp3_client_exchanges(void *context, size_t count, int uses_table) {
    static const nghttp3_nv request[] = REQUEST("GET");
    nghttp3_client *client = context;
    const http3_script *script = client->script;
    const uint8_t *response = uses_table ? script->table_response : script->response;
    size_t response_count = uses_table ? script->table_response_count : script->response_count;
    client->total = 0;
    for (size_t i = 0; i < count; i++) {
        int64_t stream = submit(client, request, NULL);
        if (stream < 0 || !flush(client)) return 0;
        if (!receive(client, stream, response, response_count, 1) || !finish(client, stream)) return 0;
    }
    return client->total;
}

uint64_t nghttp3_client_download(void *context) {
    static const nghttp3_nv request[] = REQUEST("GET");
    nghttp3_client *client = context;
    const http3_script *script = client->script;
    client->total = 0;
    int64_t stream = submit(client, request, NULL);
    if (stream < 0 || !flush(client) || !receive(client, stream, script->head, script->head_count, 0)) return 0;
    for (int i = 0; i < ROUNDS; i++) {
        if (!receive(client, stream, script->data, script->data_count, 0)) return 0;
    }
    return receive(client, stream, NULL, 0, 1) && finish(client, stream) ? client->total : 0;
}

uint64_t nghttp3_client_upload(void *context) {
    static const nghttp3_nv request[] = REQUEST("POST");
    static const nghttp3_data_reader body = { read_body };
    nghttp3_client *client = context;
    client->to_send = BODY;
    client->sent = 0;
    int64_t stream = submit(client, request, &body);
    if (stream < 0 || !flush(client) || client->sent != BODY) return 0;
    if (!receive(client, stream, client->script->response, client->script->response_count, 1) || !finish(client, stream)) return 0;
    return client->sent;
}
