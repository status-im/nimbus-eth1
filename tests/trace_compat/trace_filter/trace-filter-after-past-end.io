// returns no traces when after is past the last trace
>> {"jsonrpc":"2.0","id":1,"method":"trace_filter","params":[{"after":9223372036854775807,"fromBlock":"0x3","toBlock":"0x5"}]}
<< {"jsonrpc":"2.0","id":1,"result":[]}
