package main

import (
	"bufio"
	"fmt"
	"os"

	"github.com/rclone/rclone/wharfbridge/engine"
)

func main() {
	if len(os.Args) == 2 && os.Args[1] == "-ping" {
		fmt.Println(engine.Call(`{"op":"ping"}`))
		return
	}
	in := bufio.NewScanner(os.Stdin)
	in.Buffer(make([]byte, 0, 1<<20), 8<<20)
	out := bufio.NewWriter(os.Stdout)
	for in.Scan() {
		fmt.Fprintln(out, engine.Call(in.Text()))
		out.Flush()
	}
	if err := in.Err(); err != nil {
		fmt.Fprintf(os.Stderr, "verify: %v\n", err)
		os.Exit(2)
	}
}
