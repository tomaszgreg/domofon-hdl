package preproc_pkg;
  function automatic logic [7:0] rgb_to_gray(
    input logic [7:0] r,
    input logic [7:0] g,
    input logic [7:0] b
  );
    logic [17:0] weighted;
    begin
      weighted = ({10'd0, r} * 18'd77) +
                 ({10'd0, g} * 18'd150) +
                 ({10'd0, b} * 18'd29);
      rgb_to_gray = weighted[15:8];
    end
  endfunction

  function automatic logic in_rect(
    input logic [15:0] x,
    input logic [15:0] y,
    input logic [15:0] roi_x,
    input logic [15:0] roi_y,
    input logic [15:0] roi_w,
    input logic [15:0] roi_h
  );
    begin
      in_rect = (x >= roi_x) &&
                (y >= roi_y) &&
                (x < roi_x + roi_w) &&
                (y < roi_y + roi_h);
    end
  endfunction
endpackage
