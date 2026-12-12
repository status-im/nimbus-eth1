// rejects a negative count instead of crashing
>> {"jsonrpc":"2.0","id":1,"method":"trace_filter","params":[{"count":-1,"fromBlock":"0x3","toBlock":"0x5"}]}
<< {"jsonrpc":"2.0","id":1,"error":{"code":-32602,"message":"count must not be negative"}}
