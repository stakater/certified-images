package bad

import "fmt"

// Bad is badly formatted (gofmt) and passes a string to %d (go vet).
func Bad() {
fmt.Printf("%d\n", "not a number")
}
