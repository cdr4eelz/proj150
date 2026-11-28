// scratch: GPU draw-time measurement through the real MemoryDDR/RequestController/MigUiAdapter + stub MIG
integer pf_wr_n = 0, pf_rd_n = 0;
always @(posedge clk_mig_ui) if (dut.u_mig_arty_a7_100.app_en && dut.u_mig_arty_a7_100.app_rdy) begin
    if (dut.u_mig_arty_a7_100.app_cmd == 3'b000) pf_wr_n = pf_wr_n + 1; else pf_rd_n = pf_rd_n + 1;
end
// requests (32 B) popped from mig_caf by the adapter, and UI clocks elapsed
integer pf_wreq_n = 0, pf_rreq_n = 0, pf_ui_n = 0;
always @(posedge clk_mig_ui) begin
    pf_ui_n = pf_ui_n + 1;
    if (dut.fifo_caf_rd_en && dut.fifo_caf_valid) begin
        if (dut.fifo_caf_dout[30:28] == 3'b000) pf_wreq_n = pf_wreq_n + 1; else pf_rreq_n = pf_rreq_n + 1;
    end
end
integer pp_i, pp_x, pp_y, pp_sx;
task pp_report(input [255:0] label);
    reg ok; integer w0, r0, c, wr0, rr0, u0;
    begin
        w0 = pf_wr_n; r0 = pf_rd_n; wr0 = pf_wreq_n; rr0 = pf_rreq_n; u0 = pf_ui_n;
        gp_run(6'd2, ok);
        $display("PERF %-34s gp_cycles=%7d (%8.3f us @50MHz)  UI writes(beats)=%0d reads=%0d | wr_req=%0d rd_req=%0d ui_clk=%0d (%0.2f ui clk/wr_req)",
                 label, gp_cycles, gp_cycles*0.02, pf_wr_n - w0, pf_rd_n - r0, pf_wreq_n - wr0, pf_rreq_n - rr0, pf_ui_n - u0, 1.0*(pf_ui_n - u0)/((pf_wreq_n - wr0) ? (pf_wreq_n - wr0) : 1));
    end
endtask
task gp_perf;
    begin
        gpc_n = 0; gpc_fill(24'h112233); gpc_end; pp_report("FILL only");
        gpc_n = 0; gpc_fill(24'h112233);
        for (pp_i = 0; pp_i < 100; pp_i = pp_i + 1) gpc_line(24'hffffff, 20 + 4*pp_i, 5, 20 + 4*pp_i, 595);
        gpc_end; pp_report("FILL + 100 vertical 591px lines");
        gpc_n = 0; gpc_fill(24'h112233);
        for (pp_i = 0; pp_i < 100; pp_i = pp_i + 1) gpc_line(24'hffffff, 5, 10 + 5*pp_i, 795, 10 + 5*pp_i);
        gpc_end; pp_report("FILL + 100 horizontal 791px lines");
        gpc_n = 0; gpc_fill(24'h112233);
        for (pp_i = 0; pp_i < 400; pp_i = pp_i + 1) gpc_line(24'hffffff, 100 + (pp_i%7), 20 + pp_i, 100 + (pp_i%7), 20 + pp_i);
        gpc_end; pp_report("FILL + 400 one-pixel lines (pixl)");
        for (pp_sx = 100; pp_sx <= 700; pp_sx = pp_sx + 300) begin
            gpc_n = 0; gpc_fill(24'h112233);
            for (pp_x = pp_sx - 12; pp_x <= pp_sx + 12; pp_x = pp_x + 4)
                for (pp_y = 5; pp_y < 600; pp_y = pp_y + 16) gpc_line(24'hffffff, 10, 9, pp_x, pp_y);
            gpc_end;
            case (pp_sx) 100: pp_report("FILL + proj7 fan sweepX=100");
                         400: pp_report("FILL + proj7 fan sweepX=400");
                         default: pp_report("FILL + proj7 fan sweepX=700"); endcase
        end
    end
endtask
