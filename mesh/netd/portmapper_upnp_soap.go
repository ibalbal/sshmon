package netd

import (
	"bytes"
	"encoding/xml"
	"errors"
	"fmt"
	"io"
	"strconv"
	"strings"
)

type parsedSOAPResult struct {
	hasFault       bool
	faultCode      int
	faultDesc      string
	hasAction      bool
	externalIP     string
	internalClient string
	internalPort   uint16
}

// parseUPnPSOAPEnvelope strictly validates a SOAP 1.1 UPnP response token-by-token:
//   - exact SOAP Envelope namespace; at most one Header strictly BEFORE single Body;
//   - rejects non-whitespace character data outside captured leaf fields / Header / faultstring / faultactor
//     (including trailing garbage outside </Envelope> or stray text inside structural elements);
//   - single direct Body child: either strictly valid soap:Fault (only faultcode/faultstring/
//     faultactor/detail children, mandatory non-empty faultcode, and detail->UPnPError in
//     urn:schemas-upnp-org:control-1-0 with unique positive errorCode and no nested Fault) OR
//     <expectedAction>Response in exact expectedServiceType namespace;
//   - zero child elements in AddPortMapping/DeletePortMapping responses;
//   - text-only leaf fields in GetExternalIPAddress/GetSpecificPortMappingEntry responses.
func parseUPnPSOAPEnvelope(raw []byte, expectedServiceType, expectedAction string) (parsedSOAPResult, error) {
	var res parsedSOAPResult
	if len(bytes.TrimSpace(raw)) == 0 {
		return res, errors.New("empty upnp soap response")
	}
	dec := xml.NewDecoder(bytes.NewReader(raw))
	wantResp := expectedAction + "Response"

	var (
		stack         []xml.Name
		envelopeCount int
		headerCount   int
		bodyCount     int
		bodyChildren  int
		faultCodeText string
		faultState    soapFaultParseState
		seenFields    = make(map[string]bool)
		captureField  string
		captureDepth  int
		fieldBuf      strings.Builder
	)

	allowActionArgNS := func(space string) bool {
		return space == "" || space == expectedServiceType
	}
	allowUPnPErrNS := func(space string) bool {
		return space == "" || space == upnpControlNS
	}

	for {
		tok, err := dec.Token()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return res, fmt.Errorf("malformed upnp soap xml: %w", err)
		}
		switch t := tok.(type) {
		case xml.StartElement:
			depth := len(stack)
			if captureField != "" {
				return res, fmt.Errorf("unexpected nested element <%s> inside <%s>", t.Name.Local, captureField)
			}
			switch depth {
			case 0:
				if t.Name.Space != soapEnvelopeNS || t.Name.Local != "Envelope" {
					return res, fmt.Errorf("unexpected soap root {%s}%s", t.Name.Space, t.Name.Local)
				}
				envelopeCount++
				if envelopeCount > 1 {
					return res, errors.New("multiple soap Envelope elements")
				}
			case 1:
				switch {
				case t.Name.Space == soapEnvelopeNS && t.Name.Local == "Header":
					if bodyCount > 0 {
						return res, errors.New("soap Header must precede Body")
					}
					headerCount++
					if headerCount > 1 {
						return res, errors.New("multiple soap Header elements")
					}
				case t.Name.Space == soapEnvelopeNS && t.Name.Local == "Body":
					bodyCount++
					if bodyCount > 1 {
						return res, errors.New("multiple soap Body elements")
					}
				default:
					return res, fmt.Errorf("unexpected element {%s}%s under soap Envelope", t.Name.Space, t.Name.Local)
				}
			case 2:
				if stack[1].Space == soapEnvelopeNS && stack[1].Local == "Body" {
					bodyChildren++
					if bodyChildren > 1 {
						return res, errors.New("soap Body must contain exactly one child element")
					}
					switch {
					case t.Name.Space == soapEnvelopeNS && t.Name.Local == "Fault":
						res.hasFault = true
					case t.Name.Space == expectedServiceType && t.Name.Local == wantResp:
						res.hasAction = true
					default:
						return res, fmt.Errorf("unexpected soap Body element {%s}%s (want {%s}%s)", t.Name.Space, t.Name.Local, expectedServiceType, wantResp)
					}
				}
			default:
				if stack[1].Space == soapEnvelopeNS && stack[1].Local == "Body" {
					if res.hasAction {
						if err := validateSOAPActionChild(expectedAction, depth, t.Name, allowActionArgNS, seenFields, &captureField, &captureDepth); err != nil {
							return res, err
						}
					} else if res.hasFault {
						if err := validateSOAPFaultChild(stack, depth, t.Name, allowUPnPErrNS, &faultState, &captureField, &captureDepth); err != nil {
							return res, err
						}
					}
				}
			}
			stack = append(stack, t.Name)
		case xml.CharData:
			if captureField != "" {
				fieldBuf.Write(t)
				continue
			}
			if len(bytes.TrimSpace(t)) == 0 {
				continue
			}
			inHeader := len(stack) >= 3 && stack[1].Space == soapEnvelopeNS && stack[1].Local == "Header"
			inFaultText := res.hasFault && len(stack) == 4 &&
				stack[1].Space == soapEnvelopeNS && stack[1].Local == "Body" &&
				stack[2].Space == soapEnvelopeNS && stack[2].Local == "Fault" &&
				(stack[3].Local == "faultstring" || stack[3].Local == "faultactor")
			if !inHeader && !inFaultText {
				return res, errors.New("unexpected non-whitespace text in upnp soap structure")
			}
		case xml.EndElement:
			if len(stack) > 0 {
				if captureField != "" && len(stack) == captureDepth {
					if err := commitSOAPField(captureField, strings.TrimSpace(fieldBuf.String()), &res, &faultCodeText); err != nil {
						return res, err
					}
					captureField = ""
					captureDepth = 0
					fieldBuf.Reset()
				}
				stack = stack[:len(stack)-1]
			}
		}
	}
	if envelopeCount != 1 || bodyCount != 1 || bodyChildren != 1 {
		return res, errors.New("incomplete upnp soap envelope structure")
	}
	if res.hasFault {
		if faultState.faultCodeCount != 1 || faultCodeText == "" || faultState.upnpErrCount != 1 || faultState.errCodeCount != 1 || res.faultCode <= 0 {
			return res, errors.New("invalid or incomplete upnp soap Fault")
		}
		return res, nil
	}
	if !res.hasAction {
		return res, errors.New("missing soap action response")
	}
	switch expectedAction {
	case "GetExternalIPAddress":
		if !seenFields["NewExternalIPAddress"] || res.externalIP == "" {
			return res, errors.New("missing NewExternalIPAddress in GetExternalIPAddressResponse")
		}
	case "GetSpecificPortMappingEntry":
		if !seenFields["NewInternalClient"] || !seenFields["NewInternalPort"] {
			return res, errors.New("missing NewInternalClient/NewInternalPort in GetSpecificPortMappingEntryResponse")
		}
	}
	return res, nil
}

type soapFaultParseState struct {
	faultCodeCount   int
	faultStringCount int
	faultActorCount  int
	detailCount      int
	upnpErrCount     int
	errCodeCount     int
	errDescCount     int
}

func validateSOAPActionChild(
	action string,
	depth int,
	name xml.Name,
	allowNS func(string) bool,
	seen map[string]bool,
	captureField *string,
	captureDepth *int,
) error {
	if depth != 3 {
		return fmt.Errorf("unexpected nested element <%s> inside %sResponse", name.Local, action)
	}
	if !allowNS(name.Space) {
		return fmt.Errorf("unexpected namespace %q on <%s>", name.Space, name.Local)
	}
	switch action {
	case "AddPortMapping", "DeletePortMapping":
		return fmt.Errorf("unexpected child element <%s> inside %sResponse", name.Local, action)
	case "GetExternalIPAddress":
		if name.Local != "NewExternalIPAddress" {
			return fmt.Errorf("unexpected child <%s> in GetExternalIPAddressResponse", name.Local)
		}
	case "GetSpecificPortMappingEntry":
		switch name.Local {
		case "NewInternalPort", "NewInternalClient", "NewEnabled", "NewPortMappingDescription", "NewLeaseDuration":
		default:
			return fmt.Errorf("unexpected child <%s> in GetSpecificPortMappingEntryResponse", name.Local)
		}
	default:
		return fmt.Errorf("unexpected child <%s> in %sResponse", name.Local, action)
	}
	if seen[name.Local] {
		return fmt.Errorf("duplicate <%s> element in %sResponse", name.Local, action)
	}
	seen[name.Local] = true
	*captureField = name.Local
	*captureDepth = depth + 1
	return nil
}

func validateSOAPFaultChild(
	stack []xml.Name,
	depth int,
	name xml.Name,
	allowErrNS func(string) bool,
	st *soapFaultParseState,
	captureField *string,
	captureDepth *int,
) error {
	switch depth {
	case 3:
		if name.Space != "" {
			return fmt.Errorf("unexpected namespace %q on Fault child <%s>", name.Space, name.Local)
		}
		switch name.Local {
		case "faultcode":
			st.faultCodeCount++
			if st.faultCodeCount > 1 {
				return errors.New("duplicate soap faultcode")
			}
			*captureField = "faultcode"
			*captureDepth = depth + 1
		case "faultstring":
			st.faultStringCount++
			if st.faultStringCount > 1 {
				return errors.New("duplicate soap faultstring")
			}
		case "faultactor":
			st.faultActorCount++
			if st.faultActorCount > 1 {
				return errors.New("duplicate soap faultactor")
			}
		case "detail":
			st.detailCount++
			if st.detailCount > 1 {
				return errors.New("duplicate soap detail")
			}
		default:
			return fmt.Errorf("unexpected child <%s> inside soap Fault", name.Local)
		}
	case 4:
		if stack[3].Local != "detail" {
			return fmt.Errorf("unexpected nested element <%s> inside <%s>", name.Local, stack[3].Local)
		}
		if name.Local != "UPnPError" || name.Space != upnpControlNS {
			return fmt.Errorf("unexpected detail child {%s}%s (want {%s}UPnPError)", name.Space, name.Local, upnpControlNS)
		}
		st.upnpErrCount++
		if st.upnpErrCount > 1 {
			return errors.New("duplicate UPnPError element")
		}
	case 5:
		if stack[3].Local != "detail" || stack[4].Local != "UPnPError" || stack[4].Space != upnpControlNS {
			return fmt.Errorf("unexpected nested element <%s> inside soap Fault", name.Local)
		}
		if !allowErrNS(name.Space) {
			return fmt.Errorf("unexpected namespace %q inside UPnPError", name.Space)
		}
		switch name.Local {
		case "errorCode":
			st.errCodeCount++
			if st.errCodeCount > 1 {
				return errors.New("duplicate UPnPError errorCode")
			}
			*captureField = "errorCode"
			*captureDepth = depth + 1
		case "errorDescription":
			st.errDescCount++
			if st.errDescCount > 1 {
				return errors.New("duplicate UPnPError errorDescription")
			}
			*captureField = "errorDescription"
			*captureDepth = depth + 1
		default:
			return fmt.Errorf("unexpected child <%s> inside UPnPError", name.Local)
		}
	default:
		return fmt.Errorf("unexpected deeply nested element <%s> inside soap Fault", name.Local)
	}
	return nil
}

func commitSOAPField(field, val string, res *parsedSOAPResult, faultCodeText *string) error {
	switch field {
	case "faultcode":
		if val == "" {
			return errors.New("empty soap faultcode")
		}
		*faultCodeText = val
	case "errorCode":
		n, err := strconv.Atoi(val)
		if err != nil || n <= 0 {
			return fmt.Errorf("invalid UPnPError errorCode %q", val)
		}
		res.faultCode = n
	case "errorDescription":
		res.faultDesc = val
	case "NewExternalIPAddress":
		res.externalIP = val
	case "NewInternalClient":
		res.internalClient = val
	case "NewInternalPort":
		n, err := strconv.Atoi(val)
		if err != nil || n < 1 || n > 65535 {
			return fmt.Errorf("invalid NewInternalPort %q", val)
		}
		res.internalPort = uint16(n)
	}
	return nil
}

func formatUPnPFaultError(action string, statusCode int, parsed parsedSOAPResult) error {
	if action == "AddPortMapping" && (parsed.faultCode == 725 || strings.EqualFold(parsed.faultDesc, "OnlyPermanentLeasesSupported")) {
		return fmt.Errorf("%w: upnp error %d (%s)", ErrPermanentLeaseRejected, parsed.faultCode, parsed.faultDesc)
	}
	if parsed.faultCode > 0 || parsed.faultDesc != "" {
		return fmt.Errorf("upnp %s failed (HTTP %d, error %d: %s)", action, statusCode, parsed.faultCode, parsed.faultDesc)
	}
	return fmt.Errorf("upnp %s SOAP fault (HTTP %d)", action, statusCode)
}
