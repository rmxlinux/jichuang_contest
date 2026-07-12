import CoreTypesPkg::*;
import CoreConfigPkg::*;

module CoreStoreBuffer (
    input  logic clk,
    input  logic rst,
    input  logic clear_i,

    input  logic push_valid_i,
    input  RobIndexPath push_rob_idx_i,
    input  AddrPath push_addr_i,
    input  DataPath push_data_i,
    input  logic [3:0] push_mask_i,
    input  logic push_data_valid_i,
    input  PhyRegNumPath push_data_prd_i,
    output logic push_ready_o,

    input  logic [ISSUE_WIDTH-1:0] complete_valid_i,
    input  PhyRegNumPath [ISSUE_WIDTH-1:0] complete_prd_i,
    input  DataPath [ISSUE_WIDTH-1:0] complete_result_i,

    output logic store_complete_valid_o,
    output RobIndexPath store_complete_rob_idx_o,
    output AddrPath store_complete_addr_o,

    input  logic [RETIRE_WIDTH-1:0] commit_valid_i,
    input  RobIndexPath [RETIRE_WIDTH-1:0] commit_rob_idx_i,

    input  logic load_query_valid_i,
    input  AddrPath load_query_addr_i,
    input  logic [3:0] load_query_mask_i,
    output logic load_forward_hit_o,
    output logic load_forward_full_o,
    output DataPath load_forward_data_o,

    output logic empty_o,

    DramAccessIF.StoreBuffer dmem
);
    typedef struct packed {
        logic valid;
        logic retired;
        RobIndexPath rob_idx;
        AddrPath addr;
        DataPath data;
        logic [3:0] mask;
        logic data_valid;
        PhyRegNumPath data_prd;
        logic complete_sent;
    } store_entry_t;

    localparam int COUNT_WIDTH = $clog2(STORE_BUF_DEPTH + 1);
    localparam int STORE_BUF_INDEX_WIDTH = (STORE_BUF_DEPTH <= 1) ? 1 : $clog2(STORE_BUF_DEPTH);
    localparam logic [COUNT_WIDTH-1:0] STORE_BUF_DEPTH_COUNT = COUNT_WIDTH'(STORE_BUF_DEPTH);

    store_entry_t entry_q [STORE_BUF_DEPTH-1:0];
    store_entry_t marked_entry [STORE_BUF_DEPTH-1:0];
    store_entry_t next_entry [STORE_BUF_DEPTH-1:0];
    logic [COUNT_WIDTH-1:0] count_q;
    logic [COUNT_WIDTH-1:0] next_count;
    logic [COUNT_WIDTH-1:0] post_pop_count;
    logic pop_fire;
    logic push_fire;
    logic [3:0] forward_mask;
    DataPath forward_word;
    logic [STORE_BUF_INDEX_WIDTH-1:0] complete_index;

    function automatic DataPath align_store_data(
        input DataPath write_word,
        input logic [1:0] byte_off
    );
        begin
            align_store_data = write_word << {byte_off, 3'b000};
        end
    endfunction

    function automatic logic [3:0] align_store_mask(
        input logic [3:0] byte_en,
        input logic [1:0] byte_off
    );
        begin
            align_store_mask = (byte_en << byte_off) & 4'hf;
        end
    endfunction

    function automatic DataPath merge_word(
        input DataPath old_word,
        input DataPath write_word,
        input logic [3:0] byte_en
    );
        DataPath merged;
        begin
            merged = old_word;
            for (int b = 0; b < 4; b = b + 1) begin
                if (byte_en[b]) begin
                    merged[b*8 +: 8] = write_word[b*8 +: 8];
                end
            end
            merge_word = merged;
        end
    endfunction

    always_comb begin
        dmem.storeWriteEn = entry_q[0].valid && entry_q[0].retired &&
                            entry_q[0].data_valid;
        dmem.storeWriteAddr = entry_q[0].addr;
        dmem.storeWriteData = entry_q[0].data;
        dmem.storeWriteMask = entry_q[0].mask;

        pop_fire = dmem.storeWriteEn && dmem.storeWriteReady;
    end

    // A store can enter on the same cycle that the retired head drains.
    // This path is intentionally independent of push_valid_i.
    assign push_ready_o = !clear_i &&
                          ((count_q < STORE_BUF_DEPTH_COUNT) || pop_fire);
    assign empty_o = (count_q == '0);

    // A data-pending shell completes its ROB entry only after real data has
    // arrived.  This output is driven solely by registered StoreBuffer state,
    // avoiding a StoreBuffer-CAM-to-commit combinational path.
    always_comb begin
        store_complete_valid_o = 1'b0;
        store_complete_rob_idx_o = '0;
        store_complete_addr_o = '0;
        complete_index = '0;
        for (int i = 0; i < STORE_BUF_DEPTH; i++) begin
            if (!store_complete_valid_o && entry_q[i].valid &&
                entry_q[i].data_valid && !entry_q[i].complete_sent) begin
                store_complete_valid_o = 1'b1;
                store_complete_rob_idx_o = entry_q[i].rob_idx;
                store_complete_addr_o = entry_q[i].addr;
                complete_index = STORE_BUF_INDEX_WIDTH'(i);
            end
        end
    end

    always_comb begin
        forward_mask = '0;
        forward_word = '0;
        load_forward_hit_o = 1'b0;
        load_forward_full_o = 1'b0;
        load_forward_data_o = '0;

        for (int i = 0; i < STORE_BUF_DEPTH; i = i + 1) begin
            logic [3:0] entry_byte_mask;
            entry_byte_mask = align_store_mask(entry_q[i].mask,
                                               entry_q[i].addr[1:0]);
            if (load_query_valid_i && entry_q[i].valid &&
                (entry_q[i].addr[31:2] == load_query_addr_i[31:2]) &&
                (|(entry_byte_mask & load_query_mask_i))) begin
                load_forward_hit_o = 1'b1;
                if (entry_q[i].data_valid) begin
                    forward_word = merge_word(
                        forward_word,
                        align_store_data(entry_q[i].data,
                                         entry_q[i].addr[1:0]),
                        entry_byte_mask
                    );
                    forward_mask = forward_mask | entry_byte_mask;
                end else begin
                    // Entries are scanned oldest to youngest. A younger
                    // data-pending store invalidates any bytes contributed by
                    // an older store until an even younger ready store covers
                    // those bytes again.
                    forward_word = merge_word(forward_word, '0,
                                              entry_byte_mask);
                    forward_mask = forward_mask & ~entry_byte_mask;
                end
            end
        end

        load_forward_full_o = load_query_valid_i &&
                              ((forward_mask & load_query_mask_i) == load_query_mask_i);
        load_forward_data_o = forward_word >> {load_query_addr_i[1:0], 3'b000};
    end

    always_comb begin
        for (int i = 0; i < STORE_BUF_DEPTH; i = i + 1) begin
            marked_entry[i] = entry_q[i];
            if (store_complete_valid_o &&
                (complete_index == STORE_BUF_INDEX_WIDTH'(i))) begin
                marked_entry[i].complete_sent = 1'b1;
            end
            for (int w = 0; w < ISSUE_WIDTH; w++) begin
                if (complete_valid_i[w] && marked_entry[i].valid &&
                    !marked_entry[i].data_valid &&
                    (complete_prd_i[w] != '0) &&
                    (marked_entry[i].data_prd == complete_prd_i[w])) begin
                    marked_entry[i].data = complete_result_i[w];
                    marked_entry[i].data_valid = 1'b1;
                end
            end
            for (int c = 0; c < RETIRE_WIDTH; c = c + 1) begin
                if (commit_valid_i[c] &&
                    marked_entry[i].valid &&
                    !marked_entry[i].retired &&
                    (marked_entry[i].rob_idx == commit_rob_idx_i[c])) begin
                    marked_entry[i].retired = 1'b1;
                end
            end

        end

        // StoreBuffer removes only its retired head. Use an adjacent shift for
        // that single pop instead of a general count-indexed compaction mux.
        post_pop_count = count_q - COUNT_WIDTH'(pop_fire);
        for (int i = 0; i < STORE_BUF_DEPTH; i = i + 1) begin
            next_entry[i] = marked_entry[i];
            if (pop_fire) begin
                if (i < STORE_BUF_DEPTH - 1) begin
                    next_entry[i] = marked_entry[i + 1];
                end else begin
                    next_entry[i] = '0;
                end
            end
        end

        // In-order retirement guarantees that stores surviving recovery form
        // a contiguous prefix. Invalidate the speculative suffix in place.
        next_count = post_pop_count;
        if (clear_i) begin
            next_count = '0;
            for (int i = 0; i < STORE_BUF_DEPTH; i = i + 1) begin
                if (next_entry[i].valid && next_entry[i].retired) begin
                    next_count = next_count + 1'b1;
                end else begin
                    next_entry[i] = '0;
                end
            end
        end

        push_fire = push_valid_i && push_ready_o;
        if (push_fire) begin
            next_entry[post_pop_count[STORE_BUF_INDEX_WIDTH-1:0]].valid = 1'b1;
            next_entry[post_pop_count[STORE_BUF_INDEX_WIDTH-1:0]].retired = 1'b0;
            next_entry[post_pop_count[STORE_BUF_INDEX_WIDTH-1:0]].rob_idx = push_rob_idx_i;
            next_entry[post_pop_count[STORE_BUF_INDEX_WIDTH-1:0]].addr = push_addr_i;
            next_entry[post_pop_count[STORE_BUF_INDEX_WIDTH-1:0]].data = push_data_i;
            next_entry[post_pop_count[STORE_BUF_INDEX_WIDTH-1:0]].mask = push_mask_i;
            next_entry[post_pop_count[STORE_BUF_INDEX_WIDTH-1:0]].data_valid =
                push_data_valid_i;
            next_entry[post_pop_count[STORE_BUF_INDEX_WIDTH-1:0]].data_prd =
                push_data_prd_i;
            // Execute reports completion for a store whose data was already
            // ready at shell allocation.  Only a data-pending shell needs the
            // dedicated completion output above.
            next_entry[post_pop_count[STORE_BUF_INDEX_WIDTH-1:0]].complete_sent =
                push_data_valid_i;
            next_count = post_pop_count + 1'b1;
        end

    end

    always_ff @(posedge clk or posedge rst) begin
        if (rst) begin
            count_q <= '0;
            // Only validity is observed after reset. Payload is overwritten by
            // next_entry before an entry becomes visible, avoiding a wide
            // asynchronous reset network on the store buffer.
            for (int i = 0; i < STORE_BUF_DEPTH; i = i + 1) begin
                entry_q[i].valid <= 1'b0;
                entry_q[i].retired <= 1'b0;
                entry_q[i].data_valid <= 1'b0;
                entry_q[i].complete_sent <= 1'b0;
            end
        end else begin
            for (int i = 0; i < STORE_BUF_DEPTH; i = i + 1) begin
                entry_q[i] <= next_entry[i];
            end
            count_q <= next_count;
        end
    end

`ifdef VERILATOR_TB
    always_ff @(posedge clk) begin
        if (!rst) begin
            assert (!(dmem.storeWriteEn && !entry_q[0].data_valid))
                else $error("StoreBuffer drained a shell without store data");
            for (int c = 0; c < RETIRE_WIDTH; c++) begin
                if (commit_valid_i[c]) begin
                    for (int i = 0; i < STORE_BUF_DEPTH; i++) begin
                        if (entry_q[i].valid &&
                            (entry_q[i].rob_idx == commit_rob_idx_i[c])) begin
                            assert (entry_q[i].data_valid &&
                                    entry_q[i].complete_sent)
                                else $error(
                                    "store retired before data completion"
                                );
                        end
                    end
                end
            end
        end
    end
`endif
endmodule : CoreStoreBuffer
