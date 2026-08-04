package preproc_pkg;
  // rgb_to_gray lived here until the pixel pipeline started taking the
  // decoder's Y plane directly. It only ever computed an identity in
  // production -- the host replicated one gray byte into B/G/R and the
  // weights sum to 256 -- and for HD it was the wrong matrix anyway:
  // BT.601 weights over BT.709 content.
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
