// IEEE reflected CRC32, raw state; data byte 0 is consumed first.
`ifdef CRC32_WORD_IN_MODULE
function [31:0] crc_word;
input [31:0] crc,data;
reg [63:0] x;
begin
    x={data,crc};
    crc_word[0]=^(x & 64'h04d101df04d101df);
    crc_word[1]=^(x & 64'h09a203be09a203be);
    crc_word[2]=^(x & 64'h1344077d1344077d);
    crc_word[3]=^(x & 64'h26880efa26880efa);
    crc_word[4]=^(x & 64'h4d101df44d101df4);
    crc_word[5]=^(x & 64'h9a203be99a203be9);
    crc_word[6]=^(x & 64'h3091760d3091760d);
    crc_word[7]=^(x & 64'h6122ec1a6122ec1a);
    crc_word[8]=^(x & 64'hc245d835c245d835);
    crc_word[9]=^(x & 64'h805ab1b5805ab1b5);
    crc_word[10]=^(x & 64'h046462b5046462b5);
    crc_word[11]=^(x & 64'h08c8c56a08c8c56a);
    crc_word[12]=^(x & 64'h11918ad411918ad4);
    crc_word[13]=^(x & 64'h232315a9232315a9);
    crc_word[14]=^(x & 64'h46462b5346462b53);
    crc_word[15]=^(x & 64'h8c8c56a68c8c56a6);
    crc_word[16]=^(x & 64'h1dc9ac921dc9ac92);
    crc_word[17]=^(x & 64'h3b9359243b935924);
    crc_word[18]=^(x & 64'h7726b2497726b249);
    crc_word[19]=^(x & 64'hee4d6493ee4d6493);
    crc_word[20]=^(x & 64'hd84bc8f9d84bc8f9);
    crc_word[21]=^(x & 64'hb446902db446902d);
    crc_word[22]=^(x & 64'h6c5c21846c5c2184);
    crc_word[23]=^(x & 64'hd8b84309d8b84309);
    crc_word[24]=^(x & 64'hb5a187ccb5a187cc);
    crc_word[25]=^(x & 64'h6f920e466f920e46);
    crc_word[26]=^(x & 64'hdf241c8cdf241c8c);
    crc_word[27]=^(x & 64'hba9938c7ba9938c7);
    crc_word[28]=^(x & 64'h71e3705171e37051);
    crc_word[29]=^(x & 64'he3c6e0a3e3c6e0a3);
    crc_word[30]=^(x & 64'hc35cc098c35cc098);
    crc_word[31]=^(x & 64'h826880ef826880ef);
end
endfunction
`endif
