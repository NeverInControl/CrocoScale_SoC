`resetall
`timescale 1ns / 1ps

/* ===============================================================================================
 * Vivado UltraRAM (URAM288) AXI4 System Memory Wrapper (24 MB Physical Capacity)
 * Target: Xilinx Virtex UltraScale+ (AMD VCU118 Evaluation Kit, xcvu9p)
 *
 * Architecture:
 * - Maps a 32-bit AXI4 Slave interface onto 64-bit wide (8-byte lane) single-port (1RW)
 *   UltraRAM arrays so Vivado utilizes all 8 byte lanes of each 4096x72 URAM288 primitive
 *   (32 KB per URAM288 block).
 * - Instantiates two power-of-2 UltraRAM banks totaling 24 MB (768 / 960 URAM288 blocks = 80%):
 *     * mem_lo: 16 MB (2,097,152 x 64-bit words, byte addresses 0x0000_0000 .. 0x00FF_FFFF) -> 512 URAM288
 *     * mem_hi:  8 MB (1,048,576 x 64-bit words, byte addresses 0x0100_0000 .. 0x017F_FFFF) -> 256 URAM288
 * - Arbitrates single-port 1RW access per cycle (prioritizing writes and stalling read advancement
 *   for 1 cycle if a write beat occurs simultaneously).
 * =============================================================================================== */

module axi_ram #(
    parameter DATA_WIDTH      = 32,
    parameter ADDR_WIDTH      = 25,
    parameter STRB_WIDTH      = (DATA_WIDTH/8),
    parameter ID_WIDTH        = 8,
    parameter PIPELINE_OUTPUT = 0
)(
    input  wire                   clk,
    input  wire                   rst,

    input  wire [ID_WIDTH-1:0]    s_axi_awid,
    input  wire [ADDR_WIDTH-1:0]  s_axi_awaddr,
    input  wire [7:0]             s_axi_awlen,
    input  wire [2:0]             s_axi_awsize,
    input  wire [1:0]             s_axi_awburst,
    input  wire                   s_axi_awlock,
    input  wire [3:0]             s_axi_awcache,
    input  wire [2:0]             s_axi_awprot,
    input  wire                   s_axi_awvalid,
    output wire                   s_axi_awready,
    input  wire [DATA_WIDTH-1:0]  s_axi_wdata,
    input  wire [STRB_WIDTH-1:0]  s_axi_wstrb,
    input  wire                   s_axi_wlast,
    input  wire                   s_axi_wvalid,
    output wire                   s_axi_wready,
    output wire [ID_WIDTH-1:0]    s_axi_bid,
    output wire [1:0]             s_axi_bresp,
    output wire                   s_axi_bvalid,
    input  wire                   s_axi_bready,
    input  wire [ID_WIDTH-1:0]    s_axi_arid,
    input  wire [ADDR_WIDTH-1:0]  s_axi_araddr,
    input  wire [7:0]             s_axi_arlen,
    input  wire [2:0]             s_axi_arsize,
    input  wire [1:0]             s_axi_arburst,
    input  wire                   s_axi_arlock,
    input  wire [3:0]             s_axi_arcache,
    input  wire [2:0]             s_axi_arprot,
    input  wire                   s_axi_arvalid,
    output wire                   s_axi_arready,
    output wire [ID_WIDTH-1:0]    s_axi_rid,
    output wire [DATA_WIDTH-1:0]  s_axi_rdata,
    output wire [1:0]             s_axi_rresp,
    output wire                   s_axi_rlast,
    output wire                   s_axi_rvalid,
    input  wire                   s_axi_rready
);

localparam VALID_ADDR_WIDTH = ADDR_WIDTH - $clog2(STRB_WIDTH);

localparam [0:0]
    READ_STATE_IDLE  = 1'd0,
    READ_STATE_BURST = 1'd1;

reg [0:0] read_state_reg = READ_STATE_IDLE, read_state_next;

localparam [1:0]
    WRITE_STATE_IDLE  = 2'd0,
    WRITE_STATE_BURST = 2'd1,
    WRITE_STATE_RESP  = 2'd2;

reg [1:0] write_state_reg = WRITE_STATE_IDLE, write_state_next;

reg mem_wr_en;
reg mem_rd_en;

reg [ID_WIDTH-1:0]   read_id_reg     = {ID_WIDTH{1'b0}},   read_id_next;
reg [ADDR_WIDTH-1:0] read_addr_reg   = {ADDR_WIDTH{1'b0}}, read_addr_next;
reg [7:0]            read_count_reg  = 8'd0,               read_count_next;
reg [2:0]            read_size_reg   = 3'd0,               read_size_next;
reg [1:0]            read_burst_reg  = 2'd0,               read_burst_next;
reg [ID_WIDTH-1:0]   write_id_reg    = {ID_WIDTH{1'b0}},   write_id_next;
reg [ADDR_WIDTH-1:0] write_addr_reg  = {ADDR_WIDTH{1'b0}}, write_addr_next;
reg [7:0]            write_count_reg = 8'd0,               write_count_next;
reg [2:0]            write_size_reg  = 3'd0,               write_size_next;
reg [1:0]            write_burst_reg = 2'd0,               write_burst_next;

reg                  s_axi_awready_reg    = 1'b0,               s_axi_awready_next;
reg                  s_axi_wready_reg     = 1'b0,               s_axi_wready_next;
reg [ID_WIDTH-1:0]   s_axi_bid_reg        = {ID_WIDTH{1'b0}},   s_axi_bid_next;
reg                  s_axi_bvalid_reg     = 1'b0,               s_axi_bvalid_next;
reg                  s_axi_arready_reg    = 1'b0,               s_axi_arready_next;
reg [ID_WIDTH-1:0]   s_axi_rid_reg        = {ID_WIDTH{1'b0}},   s_axi_rid_next;
reg                  s_axi_rlast_reg      = 1'b0,               s_axi_rlast_next;
reg                  s_axi_rvalid_reg     = 1'b0,               s_axi_rvalid_next;
reg [ID_WIDTH-1:0]   s_axi_rid_pipe_reg   = {ID_WIDTH{1'b0}};
reg [DATA_WIDTH-1:0] s_axi_rdata_pipe_reg = {DATA_WIDTH{1'b0}};
reg                  s_axi_rlast_pipe_reg = 1'b0;
reg                  s_axi_rvalid_pipe_reg = 1'b0;

// -------------------------------------------------------------------------
// 24 MB UltraRAM Storage (16 MB Lower Bank + 8 MB Upper Bank, 64-bit Wide)
// -------------------------------------------------------------------------
localparam LO_ROW_ADDR_W = 21; // 2^21 x 8B = 16 MB (512 URAM288)
localparam HI_ROW_ADDR_W = 20; // 2^20 x 8B =  8 MB (256 URAM288)

(* ram_style = "ultra" *)
reg [63:0] mem_lo [(2**LO_ROW_ADDR_W)-1:0];

(* ram_style = "ultra" *)
reg [63:0] mem_hi [(2**HI_ROW_ADDR_W)-1:0];

reg [63:0] lo_rdata_reg;
reg [63:0] hi_rdata_reg;
reg        read_is_hi_reg    = 1'b0;
reg        read_word_sel_reg = 1'b0;

wire [VALID_ADDR_WIDTH-1:0] read_addr_valid  = read_addr_reg  >> (ADDR_WIDTH - VALID_ADDR_WIDTH);
wire [VALID_ADDR_WIDTH-1:0] write_addr_valid = write_addr_reg >> (ADDR_WIDTH - VALID_ADDR_WIDTH);

// 64-bit row address [21:0] and 32-bit word lane select [0]
wire [21:0] write_row_addr = write_addr_valid[22:1];
wire        write_word_sel = write_addr_valid[0];
wire        write_is_hi    = write_row_addr[21];

wire [21:0] read_row_addr  = read_addr_valid[22:1];
wire        read_word_sel  = read_addr_valid[0];
wire        read_is_hi     = read_row_addr[21];

wire [7:0]  write_strb_64  = write_word_sel ? {s_axi_wstrb, 4'b0000} : {4'b0000, s_axi_wstrb};
wire [63:0] write_data_64  = {s_axi_wdata, s_axi_wdata};

wire        lo_wr_en       = mem_wr_en && !write_is_hi;
wire        lo_rd_en       = mem_rd_en && !read_is_hi;
wire        lo_en          = lo_wr_en || lo_rd_en;
wire [LO_ROW_ADDR_W-1:0] lo_addr = lo_wr_en ? write_row_addr[LO_ROW_ADDR_W-1:0]
                                            : read_row_addr[LO_ROW_ADDR_W-1:0];

wire        hi_wr_en       = mem_wr_en && write_is_hi;
wire        hi_rd_en       = mem_rd_en && read_is_hi;
wire        hi_en          = hi_wr_en || hi_rd_en;
wire [HI_ROW_ADDR_W-1:0] hi_addr = hi_wr_en ? write_row_addr[HI_ROW_ADDR_W-1:0]
                                            : read_row_addr[HI_ROW_ADDR_W-1:0];

wire [63:0] s_axi_rdata_64  = read_is_hi_reg ? hi_rdata_reg : lo_rdata_reg;
wire [31:0] s_axi_rdata_reg = read_word_sel_reg ? s_axi_rdata_64[63:32] : s_axi_rdata_64[31:0];

assign s_axi_awready = s_axi_awready_reg;
assign s_axi_wready  = s_axi_wready_reg;
assign s_axi_bid     = s_axi_bid_reg;
assign s_axi_bresp   = 2'b00;
assign s_axi_bvalid  = s_axi_bvalid_reg;
assign s_axi_arready = s_axi_arready_reg;
assign s_axi_rid     = PIPELINE_OUTPUT ? s_axi_rid_pipe_reg   : s_axi_rid_reg;
assign s_axi_rdata   = PIPELINE_OUTPUT ? s_axi_rdata_pipe_reg : s_axi_rdata_reg;
assign s_axi_rresp   = 2'b00;
assign s_axi_rlast   = PIPELINE_OUTPUT ? s_axi_rlast_pipe_reg : s_axi_rlast_reg;
assign s_axi_rvalid  = PIPELINE_OUTPUT ? s_axi_rvalid_pipe_reg : s_axi_rvalid_reg;

integer b_lo, b_hi;

// Single-port (1RW) UltraRAM Bank 0: 16 MB (512 URAM288)
always @(posedge clk) begin
    if (lo_en) begin
        if (lo_wr_en) begin
            for (b_lo = 0; b_lo < 8; b_lo = b_lo + 1) begin
                if (write_strb_64[b_lo]) begin
                    mem_lo[lo_addr][8*b_lo +: 8] <= write_data_64[8*b_lo +: 8];
                end
            end
        end else begin
            lo_rdata_reg <= mem_lo[lo_addr];
        end
    end
end

// Single-port (1RW) UltraRAM Bank 1: 8 MB (256 URAM288)
always @(posedge clk) begin
    if (hi_en) begin
        if (hi_wr_en) begin
            for (b_hi = 0; b_hi < 8; b_hi = b_hi + 1) begin
                if (write_strb_64[b_hi]) begin
                    mem_hi[hi_addr][8*b_hi +: 8] <= write_data_64[8*b_hi +: 8];
                end
            end
        end else begin
            hi_rdata_reg <= mem_hi[hi_addr];
        end
    end
end

always @* begin
    write_state_next = WRITE_STATE_IDLE;

    mem_wr_en = 1'b0;

    write_id_next    = write_id_reg;
    write_addr_next  = write_addr_reg;
    write_count_next = write_count_reg;
    write_size_next  = write_size_reg;
    write_burst_next = write_burst_reg;

    s_axi_awready_next = 1'b0;
    s_axi_wready_next  = 1'b0;
    s_axi_bid_next     = s_axi_bid_reg;
    s_axi_bvalid_next  = s_axi_bvalid_reg && !s_axi_bready;

    case (write_state_reg)
        WRITE_STATE_IDLE: begin
            s_axi_awready_next = 1'b1;

            if (s_axi_awready && s_axi_awvalid) begin
                write_id_next    = s_axi_awid;
                write_addr_next  = s_axi_awaddr;
                write_count_next = s_axi_awlen;
                write_size_next  = s_axi_awsize < $clog2(STRB_WIDTH) ? s_axi_awsize : $clog2(STRB_WIDTH);
                write_burst_next = s_axi_awburst;

                s_axi_awready_next = 1'b0;
                s_axi_wready_next  = 1'b1;
                write_state_next   = WRITE_STATE_BURST;
            end else begin
                write_state_next = WRITE_STATE_IDLE;
            end
        end
        WRITE_STATE_BURST: begin
            s_axi_wready_next = 1'b1;

            if (s_axi_wready && s_axi_wvalid) begin
                mem_wr_en = 1'b1;
                if (write_burst_reg != 2'b00) begin
                    write_addr_next = write_addr_reg + (1 << write_size_reg);
                end
                write_count_next = write_count_reg - 1;
                if (write_count_reg > 0) begin
                    write_state_next = WRITE_STATE_BURST;
                end else begin
                    s_axi_wready_next = 1'b0;
                    if (s_axi_bready || !s_axi_bvalid) begin
                        s_axi_bid_next     = write_id_reg;
                        s_axi_bvalid_next  = 1'b1;
                        s_axi_awready_next = 1'b1;
                        write_state_next   = WRITE_STATE_IDLE;
                    end else begin
                        write_state_next = WRITE_STATE_RESP;
                    end
                end
            end else begin
                write_state_next = WRITE_STATE_BURST;
            end
        end
        WRITE_STATE_RESP: begin
            if (s_axi_bready || !s_axi_bvalid) begin
                s_axi_bid_next     = write_id_reg;
                s_axi_bvalid_next  = 1'b1;
                s_axi_awready_next = 1'b1;
                write_state_next   = WRITE_STATE_IDLE;
            end else begin
                write_state_next = WRITE_STATE_RESP;
            end
        end
    endcase
end

always @(posedge clk) begin
    write_state_reg <= write_state_next;

    write_id_reg    <= write_id_next;
    write_addr_reg  <= write_addr_next;
    write_count_reg <= write_count_next;
    write_size_reg  <= write_size_next;
    write_burst_reg <= write_burst_next;

    s_axi_awready_reg <= s_axi_awready_next;
    s_axi_wready_reg  <= s_axi_wready_next;
    s_axi_bid_reg     <= s_axi_bid_next;
    s_axi_bvalid_reg  <= s_axi_bvalid_next;

    if (rst) begin
        write_state_reg   <= WRITE_STATE_IDLE;
        s_axi_awready_reg <= 1'b0;
        s_axi_wready_reg  <= 1'b0;
        s_axi_bvalid_reg  <= 1'b0;
    end
end

always @* begin
    read_state_next = READ_STATE_IDLE;

    mem_rd_en = 1'b0;

    s_axi_rid_next    = s_axi_rid_reg;
    s_axi_rlast_next  = s_axi_rlast_reg;
    s_axi_rvalid_next = s_axi_rvalid_reg && !(s_axi_rready || (PIPELINE_OUTPUT && !s_axi_rvalid_pipe_reg));

    read_id_next    = read_id_reg;
    read_addr_next  = read_addr_reg;
    read_count_next = read_count_reg;
    read_size_next  = read_size_reg;
    read_burst_next = read_burst_reg;

    s_axi_arready_next = 1'b0;

    case (read_state_reg)
        READ_STATE_IDLE: begin
            s_axi_arready_next = 1'b1;

            if (s_axi_arready && s_axi_arvalid) begin
                read_id_next    = s_axi_arid;
                read_addr_next  = s_axi_araddr;
                read_count_next = s_axi_arlen;
                read_size_next  = s_axi_arsize < $clog2(STRB_WIDTH) ? s_axi_arsize : $clog2(STRB_WIDTH);
                read_burst_next = s_axi_arburst;

                s_axi_arready_next = 1'b0;
                read_state_next    = READ_STATE_BURST;
            end else begin
                read_state_next = READ_STATE_IDLE;
            end
        end
        READ_STATE_BURST: begin
            if ((s_axi_rready || (PIPELINE_OUTPUT && !s_axi_rvalid_pipe_reg) || !s_axi_rvalid_reg) && !mem_wr_en) begin
                mem_rd_en         = 1'b1;
                s_axi_rvalid_next = 1'b1;
                s_axi_rid_next    = read_id_reg;
                s_axi_rlast_next  = read_count_reg == 0;
                if (read_burst_reg != 2'b00) begin
                    read_addr_next = read_addr_reg + (1 << read_size_reg);
                end
                read_count_next = read_count_reg - 1;
                if (read_count_reg > 0) begin
                    read_state_next = READ_STATE_BURST;
                end else begin
                    s_axi_arready_next = 1'b1;
                    read_state_next    = READ_STATE_IDLE;
                end
            end else begin
                read_state_next = READ_STATE_BURST;
            end
        end
    endcase
end

always @(posedge clk) begin
    read_state_reg <= read_state_next;

    read_id_reg    <= read_id_next;
    read_addr_reg  <= read_addr_next;
    read_count_reg <= read_count_next;
    read_size_reg  <= read_size_next;
    read_burst_reg <= read_burst_next;

    s_axi_arready_reg <= s_axi_arready_next;
    s_axi_rid_reg     <= s_axi_rid_next;
    s_axi_rlast_reg   <= s_axi_rlast_next;
    s_axi_rvalid_reg  <= s_axi_rvalid_next;

    if (mem_rd_en) begin
        read_is_hi_reg    <= read_is_hi;
        read_word_sel_reg <= read_word_sel;
    end

    if (!s_axi_rvalid_pipe_reg || s_axi_rready) begin
        s_axi_rid_pipe_reg    <= s_axi_rid_reg;
        s_axi_rdata_pipe_reg  <= s_axi_rdata_reg;
        s_axi_rlast_pipe_reg  <= s_axi_rlast_reg;
        s_axi_rvalid_pipe_reg <= s_axi_rvalid_reg;
    end

    if (rst) begin
        read_state_reg        <= READ_STATE_IDLE;
        s_axi_arready_reg     <= 1'b0;
        s_axi_rvalid_reg      <= 1'b0;
        s_axi_rvalid_pipe_reg <= 1'b0;
    end
end

endmodule

`resetall

