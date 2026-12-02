package protocol

import (
	"bufio"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"sync"
)

const (
	// MaxFrameSize limits a single Channel 1 JSON-RPC message to 4 MiB.
	MaxFrameSize = 4 * 1024 * 1024
	// JSONRPCVersion is the fixed protocol version.
	JSONRPCVersion = "2.0"
)

// Standard JSON-RPC 2.0 and ACP domain error codes.
const (
	ErrCodeParse          = -32700
	ErrCodeInvalidRequest = -32600
	ErrCodeMethodNotFound = -32601
	ErrCodeInvalidParams  = -32602
	ErrCodeInternal       = -32603

	ErrCodeProcessNotFound = -32001
	ErrCodeSpawnFailed     = -32002
	ErrCodeApprovalDenied  = -32003
	ErrCodeApprovalTimeout = -32004
	ErrCodeExecTimeout     = -32005
	ErrCodeResourceLimit   = -32006
)

// Message represents a JSON-RPC 2.0 Request, Response, or Notification on Channel 1.
type Message struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      *string         `json:"id,omitempty"`
	Method  string          `json:"method,omitempty"`
	Params  json.RawMessage `json:"params,omitempty"`
	Result  json.RawMessage `json:"result,omitempty"`
	Error   *RPCError       `json:"error,omitempty"`
}

// RPCError is a structured JSON-RPC 2.0 error payload.
type RPCError struct {
	Code    int             `json:"code"`
	Message string          `json:"message"`
	Data    json.RawMessage `json:"data,omitempty"`
}

func (e *RPCError) Error() string {
	return fmt.Sprintf("rpc error (%d): %s", e.Code, e.Message)
}

func (m *Message) IsRequest() bool {
	return m.Method != "" && m.ID != nil
}

func (m *Message) IsNotification() bool {
	return m.Method != "" && m.ID == nil
}

func (m *Message) IsResponse() bool {
	return m.Method == "" && m.ID != nil
}

// NewRequest constructs a JSON-RPC request message.
func NewRequest(id, method string, params any) (*Message, error) {
	var raw json.RawMessage
	if params != nil {
		b, err := json.Marshal(params)
		if err != nil {
			return nil, err
		}
		raw = b
	}
	idCopy := id
	return &Message{
		JSONRPC: JSONRPCVersion,
		ID:      &idCopy,
		Method:  method,
		Params:  raw,
	}, nil
}

// NewNotification constructs a JSON-RPC notification message (no ID).
func NewNotification(method string, params any) (*Message, error) {
	var raw json.RawMessage
	if params != nil {
		b, err := json.Marshal(params)
		if err != nil {
			return nil, err
		}
		raw = b
	}
	return &Message{
		JSONRPC: JSONRPCVersion,
		Method:  method,
		Params:  raw,
	}, nil
}

// NewResultResponse constructs a successful JSON-RPC response.
func NewResultResponse(id string, result any) (*Message, error) {
	var raw json.RawMessage
	if result != nil {
		b, err := json.Marshal(result)
		if err != nil {
			return nil, err
		}
		raw = b
	} else {
		raw = json.RawMessage(`{}`)
	}
	idCopy := id
	return &Message{
		JSONRPC: JSONRPCVersion,
		ID:      &idCopy,
		Result:  raw,
	}, nil
}

// NewErrorResponse constructs an error JSON-RPC response.
func NewErrorResponse(id string, code int, msg string) *Message {
	idCopy := id
	return &Message{
		JSONRPC: JSONRPCVersion,
		ID:      &idCopy,
		Error: &RPCError{
			Code:    code,
			Message: msg,
		},
	}
}

// FrameCodec reads and writes length-prefixed (uint32 big-endian) JSON-RPC frames.
type FrameCodec struct {
	r   *bufio.Reader
	w   io.Writer
	wMu sync.Mutex
}

// NewFrameCodec creates a thread-safe framed JSON-RPC codec over r and w.
func NewFrameCodec(r io.Reader, w io.Writer) *FrameCodec {
	return &FrameCodec{
		r: bufio.NewReaderSize(r, 64*1024),
		w: w,
	}
}

// ReadMessage decodes a single length-prefixed JSON-RPC message.
func (c *FrameCodec) ReadMessage() (*Message, error) {
	var header [4]byte
	if _, err := io.ReadFull(c.r, header[:]); err != nil {
		return nil, err
	}
	length := binary.BigEndian.Uint32(header[:])
	if length == 0 || length > MaxFrameSize {
		return nil, fmt.Errorf("invalid frame length: %d", length)
	}
	payload := make([]byte, length)
	if _, err := io.ReadFull(c.r, payload); err != nil {
		return nil, err
	}
	var msg Message
	if err := json.Unmarshal(payload, &msg); err != nil {
		return nil, fmt.Errorf("json unmarshal failed: %w", err)
	}
	if msg.JSONRPC != JSONRPCVersion {
		return nil, errors.New("unsupported jsonrpc version")
	}
	return &msg, nil
}

// WriteMessage encodes and writes a single length-prefixed JSON-RPC message.
func (c *FrameCodec) WriteMessage(msg *Message) error {
	if msg.JSONRPC == "" {
		msg.JSONRPC = JSONRPCVersion
	}
	payload, err := json.Marshal(msg)
	if err != nil {
		return err
	}
	if len(payload) > MaxFrameSize {
		return fmt.Errorf("frame too large: %d > %d", len(payload), MaxFrameSize)
	}

	frame := make([]byte, 4+len(payload))
	binary.BigEndian.PutUint32(frame[:4], uint32(len(payload)))
	copy(frame[4:], payload)

	c.wMu.Lock()
	defer c.wMu.Unlock()
	_, err = c.w.Write(frame)
	return err
}
