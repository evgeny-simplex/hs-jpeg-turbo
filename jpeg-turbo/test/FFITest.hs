module FFITest where

import Foreign
import Foreign.C.String
import Foreign.C.Types
import MozJPEG qualified as Moz
import Test.Tasty.HUnit ((@?=))
import TurboJPEG2 qualified as TJ2

unit_pixelSize :: IO ()
unit_pixelSize = do
  map TJ2.tjPixelSize pixelFormats @?= map (Just . tablePixelSize) pixelFormats
  TJ2.tjPixelSize TJ2.TJPF_UNKNOWN @?= Nothing
  where
    pixelFormats = filter (/= TJ2.TJPF_UNKNOWN) $ map fst TJ2.tjpfNames

unit_encodeError :: IO ()
unit_encodeError =
  allocaBytes Moz.jmsgLengthMax \errorBuf ->
    with nullPtr \jpegBufPtr ->
      with 0 \jpegSizePtr -> do
        Moz.jpegTurboEncode nullPtr 0 1 TJ2.TJPF_RGB 90 nullPtr 0 jpegBufPtr jpegSizePtr errorBuf >>= (@?= -1)
        peekCString errorBuf >>= (@?= "Empty JPEG image (DNL not supported)")
        peek jpegBufPtr >>= (@?= nullPtr)

foreign import ccall "pixel_size" tablePixelSize :: TJ2.TJPF -> CInt
