module SandboxTest where

import Codec.Compression.Zlib qualified as Z
import Codec.Picture (DynamicImage(..), Image(..), Palette, Pixel16, Pixel8, PixelCMYK8(..), PixelRGB16(..), PixelRGB8(..), PixelRGBA16(..), PixelRGBA8(..), PixelYA8(..), generateImage, pixelAt)
import Codec.Picture qualified as JP
import Codec.Picture.Gif (GifDisposalMethod(..), GifEncode(..), GifFrame(..), GifLooping(..), encodeComplexGifImage)
import Codec.Picture.JPEGTurbo (encodeRGB)
import Codec.Picture.Jpg (encodeDirectJpegAtQualityWithMetadata)
import Codec.Picture.Sandbox
import Codec.Picture.Spng qualified as Spng
import Control.Concurrent (forkIO, threadDelay)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Control.Exception (evaluate, finally)
import Control.Monad (forM, forM_, join, replicateM, void)
import Crypto.Hash.MD5 qualified as MD5
import Data.Bifunctor (bimap)
import Data.Bits (complement, complementBit, shiftL, shiftR, testBit, xor, (.&.), (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Base64 qualified as B64
import Data.ByteString.Builder qualified as BB
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Internal qualified as BI
import Data.ByteString.Lazy qualified as BL
import Data.ByteString.Unsafe qualified as BU
import Data.Char (isDigit, isSpace)
import Data.Either (isLeft, isRight)
import Data.IORef (modifyIORef', newIORef, readIORef, writeIORef)
import Data.Int (Int32)
import Data.List (dropWhileEnd, foldl', isSuffixOf, mapAccumL, nub, sort, sortOn, transpose, zip4)
import Data.List.NonEmpty qualified as NE
import Data.Maybe (fromMaybe, listToMaybe, maybeToList)
import Data.Vector.Storable qualified as V
import Data.Vector.Storable.Mutable qualified as VM
import Data.Word (Word32, Word64, Word8)
import Foreign (Ptr, alloca, castPtr, copyBytes, free, peek)
import Foreign.C.Types (CInt(..), CUChar, CULong(..))
import GHC.ByteOrder (ByteOrder(..))
import GHC.Float (castDoubleToWord64, castFloatToWord32)
import Reference (JpegDecoder(..), OutputKind(..), referencePrepare)
import System.Directory (listDirectory)
import System.Environment (getEnv)
import System.FilePath (takeBaseName, (</>))
import Test.Tasty.HUnit (assertBool, assertEqual, assertFailure, (@?=))

type Samples = (String, Int, Int, V.Vector Word8)

unit_jpegMetadata :: IO ()
unit_jpegMetadata = do
  jpeg <- B.readFile $ jpegDir </> "testorig.jpg"
  let (part1, part2) = B.splitAt (B.length profile `div` 2) profile
      profile = B.pack $ take 3001 $ cycle [0 .. 255]
      tiff = "MM\0*\0\0\0\8" <> B.replicate 6 0
      icc n part = (0xE2, "ICC_PROFILE\0" <> B.pack [n, 2] <> part)
      metadata segments = do
        let input = insertJpegSegments segments jpeg
        decoded <- fmap snd <$> sandboxedWith defaultLimits Right input
        frames <- either assertFailure pure =<< openFrames (options defaultLimits Right) (const Still) input
        exif <$> decoded @?= Right (jpegExif input)
        exif (framesMetadata frames) @?= jpegExif input
        closeFrames frames
        pure decoded
  metadata [(0xE1, "Exif\0\0" <> tiff), icc 2 part2, icc 1 part1] >>= (@?= Right (Metadata (Just profile) (Just tiff)))
  metadata [icc 1 part1] >>= (@?= Right (Metadata Nothing Nothing))
  metadata [] >>= (@?= Right (Metadata Nothing Nothing))
  metadata [(0xE1, "http://ns.adobe.com/xap/1.0/\0"), (0xE1, "Exif\0\0" <> tiff), (0xE1, "Exif\0\0" <> B.reverse tiff)] >>= (@?= Right (Metadata Nothing (Just tiff)))
  let filled = B.take 2 jpeg <> "\xFF\xFF\xE1" <> be 2 (8 + B.length tiff) <> "Exif\0\0" <> tiff <> B.drop 2 jpeg
  filledMetadata <- fmap snd <$> sandboxedWith defaultLimits Right filled
  (exif <$> filledMetadata, jpegExif filled) @?= (Right (Just tiff), Nothing)

unit_jpegIccSegments :: IO ()
unit_jpegIccSegments = do
  jpeg <- B.readFile $ jpegDir </> "testorig.jpg"
  let segment = "\xFF\xE2\0\16ICC_PROFILE\0\1\1"
      inserted = 2000000 * B.length segment
      byteAt i
        | i < 2 = B.index jpeg i
        | i < 2 + inserted = B.index segment ((i - 2) `mod` B.length segment)
        | otherwise = B.index jpeg (i - inserted)
      input = fst $ B.unfoldrN (B.length jpeg + inserted) (\i -> Just (byteAt i, i + 1)) 0
  sandboxedWith defaultLimits Right input >>= (@?= Right Nothing) . fmap (iccProfile . snd)

unit_jpegProfileBeyondMemoryLimit :: IO ()
unit_jpegProfileBeyondMemoryLimit = do
  jpeg <- baselineJpeg 0 $ photo (64, 48)
  let chunkSize = 65519
      profile = fst $ B.unfoldrN (255 * chunkSize) (\b -> Just (b, b + 1)) (0 :: Word8)
      segment n = B.pack [0xFF, 0xE2, 0xFF, 0xFF] <> "ICC_PROFILE\0" <> B.pack [n, 255] <> B.take chunkSize (B.drop (fromIntegral (n - 1) * chunkSize) profile)
      withProfile = B.concat $ B.take 2 jpeg : map segment [1 .. 255] <> [B.drop 2 jpeg]
      decode memory = fmap (fmap \(image, Metadata {iccProfile}) -> (samples image, iccProfile)) . sandboxedWith defaultLimits {memoryLimitMB = memory} Right
  (pixels, _) <- decode 24 jpeg >>= either assertFailure pure
  decode 256 withProfile >>= (@?= Right (pixels, Just profile))
  decode 24 withProfile >>= (@?= Right (pixels, Nothing))

unit_jpegSameAsJuicyPixels :: IO ()
unit_jpegSameAsJuicyPixels = do
  let grey = generateImage (\x y -> fromIntegral (x * 3 + y * 5)) 37 23 :: Image Pixel8
      jpeg = BL.toStrict $ encodeDirectJpegAtQualityWithMetadata 90 mempty grey
  Right (ImageY8 expected) <- pure $ JP.decodeJpeg jpeg
  Right (ImageY8 actual, _) <- sandboxedWith defaultLimits Right jpeg
  (imageWidth actual, imageHeight actual) @?= (37, 23)
  assertBool "decoded sample differs by more than 3" $ V.and $ V.zipWith (\a b -> abs (fromIntegral a - fromIntegral b :: Int) <= 3) (imageData actual) (imageData expected)

unit_jpegScales :: IO ()
unit_jpegScales = forM_ [(37, 23), (1001, 999), (65500, 1)] \(w, h) -> do
  jpeg <- encodeRGB 100 Nothing (generateImage (\_ _ -> PixelRGB8 200 100 50) w h)
  forM_ [1, 2, 4, 8] \d -> do
    let size = ((w + d - 1) `div` d, (h + d - 1) `div` d)
    sandboxedWith defaultLimits (const $ Right size) jpeg >>= \case
      Right (ImageRGB8 Image {imageWidth, imageHeight, imageData}, _) -> do
        (imageWidth, imageHeight) @?= size
        V.length imageData @?= imageWidth * imageHeight * 3
        assertBool "decoded colour differs by more than 2" $ and $ zipWith closeEnough (V.toList imageData) (cycle [200, 100, 50])
      _ -> assertFailure "not decoded as RGB"
  where
    closeEnough a b = abs (fromIntegral a - b :: Int) <= 2

unit_jpegArithmetic :: IO ()
unit_jpegArithmetic = do
  arithmetic <- B.readFile $ jpegDir </> "testimgari.jpg"
  huffman <- B.readFile $ jpegDir </> "testimgint.jpg"
  forM_ [1, 2, 4, 8] \d -> do
    let size (w, h) = Right ((w + d - 1) `div` d, (h + d - 1) `div` d)
    actual <- fmap (samples . fst) <$> sandboxedWith defaultLimits size arithmetic
    expected <- fmap (samples . fst) <$> sandboxedWith defaultLimits size huffman
    assertBool ("arithmetic-coded JPEG decoded differently at 1/" <> show d) $ isRight actual && actual == expected

unit_jpegUnsupported :: IO ()
unit_jpegUnsupported = do
  precision12 <- B.readFile $ jpegDir </> "testorig12.jpg"
  lossless <- cJpeg losslessJpeg
  sandboxedWith defaultLimits Right precision12 >>= (@?= Left "unsupported data precision") . void
  sandboxedWith defaultLimits Right lossless >>= (@?= Left "unsupported lossless JPEG") . void

unit_jpegTruncated :: IO ()
unit_jpegTruncated = do
  jpeg <- baselineJpeg 0 $ photo (64, 64)
  progressive <- encodeRGB 90 Nothing $ photo (64, 64)
  let decode = fmap (fmap (samples . fst)) . sandboxedWith defaultLimits Right
      headerEnd = scanStart jpeg
      row (_, w, _, v) y = V.slice (y * w * 3) (w * 3) v
  full <- decode jpeg >>= either assertFailure pure
  decode (B.take 2 jpeg) >>= (@?= Left "no image in JPEG")
  decode (B.take (markerOffset "\xFF\xDA" jpeg) jpeg) >>= (@?= Left "Invalid JPEG file structure: missing SOS marker")
  decode (B.take (B.length jpeg - 1) jpeg) >>= (@?= Right full)
  received <- decode (B.take (headerEnd + (B.length jpeg - headerEnd) `div` 2) jpeg) >>= either assertFailure pure
  map (row received) [0 .. 7] @?= map (row full) [0 .. 7]
  row received 63 @?= V.replicate (64 * 3) 128
  decode (B.take (B.length progressive `div` 2) progressive) >>= assertBool "progressive JPEG truncated to half refused" . isRight

unit_jpegWarnings :: IO ()
unit_jpegWarnings = do
  baseline <- baselineJpeg 0 $ photo (64, 48)
  restarts <- baselineJpeg 1 $ photo (64, 48)
  let decode = fmap (fmap (samples . fst)) . sandboxedWith defaultLimits Right
      sos = markerOffset "\xFF\xDA" baseline
      spectralEnd = sos + 6 + 2 * fromIntegral (B.index baseline (sos + 4))
      (headers, scan) = B.splitAt (scanStart restarts) restarts
      strayBytes = headers <> B.concat [if b == 0xFF && next >= 0xD0 && next <= 0xD7 then "\x12\x34\xFF" else B.singleton b | (b, next) <- B.zip scan (B.drop 1 scan <> "\0")]
  expected <- decode baseline
  assertBool "baseline JPEG refused" $ isRight expected
  decode (B.take spectralEnd baseline <> "\0" <> B.drop (spectralEnd + 1) baseline) >>= (@?= expected)
  assertBool "no restart markers" $ B.length strayBytes > B.length restarts
  expectedRestarts <- decode restarts
  assertBool "JPEG with restart markers refused" $ isRight expectedRestarts
  decode strayBytes >>= (@?= expectedRestarts)

unit_jpegAdobeCmyk :: IO ()
unit_jpegAdobeCmyk = forM_ [("Adobe transform 0, CMYK", 0), ("Adobe transform 2, YCCK", 1)] \(name, ycck) -> do
  let inks = [(0, 200, 255, 40), (180, 30, 90, 0)] :: [(Int, Int, Int, Int)]
      stored ink = fromIntegral $ 255 - ink
      adobe = generateImage (\x _ -> let (c, m, y, k) = inks !! (x `div` 16) in PixelCMYK8 (stored c) (stored m) (stored y) (stored k)) 32 16
      expected = [[(255 - v) * (255 - k) `div` 255 | v <- [c, m, y]] | (c, m, y, k) <- inks]
      centres pixels channels = [[fromIntegral $ pixels V.! ((8 * 32 + x) * channels + i) | i <- [0 .. 2]] | x <- [8, 24]]
      close shown = and $ zipWith (\a e -> abs (a - e) <= 3) (concat shown) (concat expected)
  jpeg <- V.unsafeWith (imageData adobe) \pixels -> cJpeg $ cmykJpeg pixels 32 16 ycck
  (_, image, _) <- either assertFailure pure =<< decodeImage (options defaultLimits Right) jpeg
  frames <- either assertFailure pure =<< openFrames (options defaultLimits Right) (const Still) jpeg
  frame <- either assertFailure (pure . fst) =<< readFrame frames PremultipliedRGBA (32, 16)
  closeFrames frames
  let imageColours = centres (imageData $ JP.convertRGB8 image) 3
      frameColours = centres frame 4
  assertBool (name <> ": image colours " <> show imageColours <> ", expected " <> show expected) $ close imageColours
  assertBool (name <> ": frame colours " <> show frameColours <> ", expected " <> show expected) $ close frameColours

unit_jpegMalformed :: IO ()
unit_jpegMalformed = do
  jpeg <- encodeRGB 100 Nothing jpegImage
  let withWidth w = jpegOfSize (w, 23) jpeg
      header = decodeImage DecodeOptions {limits = defaultLimits, maxPixels = maxImagePixels, outputSize = Left . show}
  forM_ [B.empty, "not a JPEG", "\xFF\xD8\xFF\xD9", withWidth 0, withWidth 65501] \input ->
    sandboxedWith defaultLimits Right input >>= assertBool "malformed JPEG decoded" . isLeft
  sandboxedWith defaultLimits Right "\xFF\xD8\xFF\xD9" >>= (@?= Left "no image in JPEG") . void
  header (withWidth 65500) >>= (@?= Left (show $ ImageHeader JPEG 65500 23 1 1)) . void

unit_jpegMaxPixels :: IO ()
unit_jpegMaxPixels = do
  jpeg <- encodeRGB 90 Nothing jpegImage
  let decode limit = decodeImage (options defaultLimits Right) {maxPixels = limit} jpeg
  decode (37 * 23 - 1) >>= (@?= Left "image is too large") . void
  decode (37 * 23) >>= assertBool "37x23 JPEG refused at 851 pixels" . isRight

unit_jpegScanLimit :: IO ()
unit_jpegScanLimit = do
  jpeg <- cJpeg progressiveJpeg
  let (headers, scans) = B.breakSubstring sos jpeg
      (dcScan, acScan) = B.breakSubstring sos (B.drop 2 scans)
      manyScans = headers <> sos <> dcScan <> B.concat (replicate 600 (B.take (B.length acScan - 2) acScan)) <> "\xFF\xD9"
  sandboxedWith defaultLimits Right manyScans >>= (@?= Left "Progressive JPEG image has more than 500 scans") . void
  where
    sos = "\xFF\xDA"

unit_pngSameAsJuicyPixels :: IO ()
unit_pngSameAsJuicyPixels = forM_ pngSuite \(name, transparent) -> do
  png <- B.readFile $ pngDir </> name <> ".png"
  let reference = either error id $ JP.decodePng png
      expected
        | transparent = ImageRGBA8 (JP.convertRGBA8 reference)
        | otherwise = ImageRGB8 (JP.convertRGB8 reference)
  sandboxedWith defaultLimits Right png >>= assertBool name . (== Right (samples expected, Nothing)) . fmap (bimap samples iccProfile)

unit_pngSameOnEveryPlatform :: IO ()
unit_pngSameOnEveryPlatform = do
  images <- forM pngSuite \(name, _) -> B.readFile (pngDir </> name <> ".png") >>= sandboxedWith defaultLimits Right >>= either assertFailure (pure . samples . fst)
  foldl (\h (_, _, _, v) -> V.foldl' fnv1a h v) fnvOffset images @?= 512529522448376465

unit_pngScaledAsAreaAverage :: IO ()
unit_pngScaledAsAreaAverage = forM_ pngSuite \(name, _) -> do
  png <- B.readFile $ pngDir </> name <> ".png"
  Right (full, _) <- sandboxedWith defaultLimits Right png
  let (layout, fullWidth, fullHeight, pixels) = samples full
      channels = if layout == "RGBA8" then 4 else 3
  forM_ [(16, 16), (11, 7), (1, 1), (32, 5), (3, 31), (31, 32)] \size@(w, h) -> do
    Right (scaled, _) <- sandboxedWith defaultLimits (const $ Right size) png
    assertBool (name <> " at " <> show size) $ samples scaled == (layout, w, h, areaAverage channels (fullWidth, fullHeight) size pixels)

unit_pngScaledSolidColour :: IO ()
unit_pngScaledSolidColour = forM_ inputs \(input, size@(w, h), pixel) ->
  sandboxedWith defaultLimits (const $ Right size) input >>= (@?= Right ((channelsOf pixel, w, h, V.concat (replicate (w * h) (V.fromList pixel))), Nothing)) . fmap (bimap samples iccProfile)
  where
    inputs =
      [ (solid 16384 16 [200, 100, 50, 128], (4096, 4), [200, 100, 50, 128])
      , (solid 16384 16 [255, 255, 255, 255], (1, 1), [255, 255, 255, 255])
      , (solid 16 16384 [255, 255, 255, 255], (4, 4096), [255, 255, 255, 255])
      , (solid 16384 16 [200, 100, 50], (4321, 5), [200, 100, 50])
      , (solid 8641 3 [255, 255, 255], (4320, 1), [255, 255, 255])
      ]
    solid columns rows pixel = pngFile [ihdr columns rows 8 (if length pixel == 4 then 6 else 2), idat (B.concat $ replicate (fromIntegral rows) $ B.pack $ 0 : concat (replicate (fromIntegral columns) pixel)), iend]
    channelsOf pixel = if length pixel == 4 then "RGBA8" else "RGB8"

unit_pngInterlaced :: IO ()
unit_pngInterlaced = do
  names <- map takeBaseName <$> testFiles pngDir ".png"
  let suitePairs = [(name, plain) | name <- names, Just plain <- [nonInterlaced name], plain `elem` names]
      noise x y = [fromIntegral $ (x * 7919 + y * 104729 + c * 1299709) `xor` (x * y) | c <- [0 .. 3 :: Int]]
  length suitePairs @?= 33
  pairs <- forM suitePairs \(name, plain) -> (name,,) <$> B.readFile (pngDir </> name <> ".png") <*> B.readFile (pngDir </> plain <> ".png")
  forM_ (("999x333 noise", adam7Png 999 333 noise, plainPng 999 333 noise) : pairs) \(name, interlacedPng, progressivePng) ->
    forM_ [Right, \(w, h) -> Right (max 1 $ w `div` 2, max 1 $ h `div` 2), \(w, h) -> Right (min 11 w, min 7 h), const $ Right (1, 1)] \size -> do
      interlacedImage <- fmap (bimap samples iccProfile) <$> sandboxedWith defaultLimits size interlacedPng
      progressiveImage <- fmap (bimap samples iccProfile) <$> sandboxedWith defaultLimits size progressivePng
      assertBool name $ isRight interlacedImage && interlacedImage == progressiveImage
  where
    nonInterlaced = \case
      'b' : 'a' : 's' : 'i' : rest -> Just ("basn" <> rest)
      's' : a : b : 'i' : rest | all isDigit [a, b] -> Just ('s' : a : b : 'n' : rest)
      _ -> Nothing

unit_pngMalformed :: IO ()
unit_pngMalformed = do
  valid <- B.readFile $ pngDir </> "basn2c08.png"
  let generated = pngFile [ihdr 16 16 8 0, idat (B.replicate (16 * 17) 0), iend]
      (idat1, idat2) = B.splitAt 3 $ snd $ idat (B.replicate (16 * 17) 0)
      split = pngFile [ihdr 16 16 8 0, ("IDAT", idat1), ("IDAT", idat2), iend]
      errors =
        [ (pngFile [ihdr 2048 2048 8 0, idat (B.replicate 2049 0), iend], "IDAT stream too short")
        , (pngFile [ihdr 65537 65537 8 0, idat (B.replicate 2 0), iend], "image width exceeds user limit")
        , (flipByte 32 generated, "invalid chunk checksum")
        , (flipByte (B.length (pngFile [ihdr 16 16 8 0, ("IDAT", idat1)]) - 1) split, "invalid chunk checksum")
        , (flipByte (B.length generated - 13) generated, "invalid chunk checksum")
        , (pngFile [ihdr 16 16 8 0, iend], "invalid chunk position")
        ]
  mapM (sandboxedWith defaultLimits Right) [generated, split] >>= assertBool "valid generated PNGs" . all isRight
  forM_ errors \(input, err) -> sandboxedWith defaultLimits Right input >>= (@?= Left err) . void
  assertCutOffPng "generated" Right generated
  assertCutOffPng "basn2c08" Right valid

unit_pngScaledMalformed :: IO ()
unit_pngScaledMalformed = forM_ ["basn2c08", "basi2c08"] \name ->
  B.readFile (pngDir </> name <> ".png") >>= assertCutOffPng name (const $ Right (11, 7))

unit_pngChunks :: IO ()
unit_pngChunks = do
  let profile = fst $ B.unfoldrN 1048576 (\b -> Just (b, b + 1)) (0 :: Word8)
      largestProfile = B.replicate 8000000 0
      pixels = idat (B.pack [0, 10, 20, 0, 30, 40])
      decodedPixels = ("RGB8", 2, 2, V.fromList [10, 10, 10, 20, 20, 20, 30, 30, 30, 40, 40, 40])
      withTexts size = pngFile $ [ihdr 2 2 8 0] <> replicate 1000 (invalidText size) <> [pixels, iend]
      invalidText size = ("zTXt", "Comment\0\0" <> flipLastByte (text size))
      text size = BL.toStrict $ Z.compress $ BL.replicate size 0
      flipLastByte input = flipByte (B.length input - 1) input
      decodeUnlimited input = decoded <$> decodeImageCounted unlimitedBudget (options defaultLimits {timeoutMs = 0} Right) input
      pixelsAndProfile = fmap \(_, image, Metadata {iccProfile}) -> (samples image, iccProfile)
  sandboxedWith defaultLimits Right (pngFile [ihdr 2 2 8 0, pixels, iend]) >>= (@?= Right decodedPixels) . fmap (samples . fst)
  sandboxedWith defaultLimits Right (pngFile [ihdr 2 2 8 0, iccp profile, pixels, iend]) >>= (@?= Right (Just profile)) . fmap (iccProfile . snd)
  decodeUnlimited (pngFile [ihdr 2 2 8 0, iccp largestProfile, pixels, iend]) >>= (@?= Right (decodedPixels, Just largestProfile)) . pixelsAndProfile
  decodeUnlimited (pngFile [ihdr 2 2 8 0, iccp (B.snoc largestProfile 0), pixels, iend]) >>= (@?= Right (decodedPixels, Nothing)) . pixelsAndProfile
  decodeUnlimited (pngFile [ihdr 2 2 8 0, ("zTXt", "Comment\0\0" <> text (16 * 1048576)), pixels, iend]) >>= assertBool "PNG with a zTXt chunk of 16 MiB refused" . isRight
  decodeUnlimited (withTexts (524288 + 1)) >>= assertBool "PNG with 1000 invalid zTXt chunks of more than 512 KiB refused" . isRight
  decodeUnlimited (pngFile [ihdr 2 2 8 0, iccp (B.replicate (64 * 1048576 + 1) 0), pixels, iend]) >>= (@?= Left "reached chunk/cache limits") . void

unit_pngProfileBeyondMemoryLimit :: IO ()
unit_pngProfileBeyondMemoryLimit = do
  let profile = B.replicate (4 * 1048576 - 4096) 0
      png chunks = pngFile $ [ihdr 2 2 8 0] <> chunks <> [idat (B.pack [0, 10, 20, 0, 30, 40]), iend]
      withProfile = png [iccp profile]
      decode memory input = fmap (\(_, image, Metadata {iccProfile}) -> (samples image, iccProfile)) . decoded <$> decodeImageCounted unlimitedBudget (options defaultLimits {memoryLimitMB = memory, timeoutMs = 0} Right) input
  (pixels, _) <- decode 256 (png []) >>= either assertFailure pure
  outcomes <- forM [2 .. 32] \memory -> fmap (bimap (== pixels) (fmap (== profile))) <$> decode memory withProfile
  map NE.head (NE.group outcomes) @?= [Left "image is too large", Right (True, Nothing), Right (True, Just True)]

unit_pngEncoded :: IO ()
unit_pngEncoded = do
  let profile = B.pack $ take 3001 $ cycle [0 .. 255]
  forM_ [((37, 23), Just profile), ((64, 48), Nothing)] \(size@(w, h), icc) -> do
    let image = gradient size
    encoded <- either assertFailure pure =<< Spng.encodePng (Spng.EncodeOptions 6 True icc) image
    sandboxedWith defaultLimits Right encoded >>= (@?= Right (("RGBA8", w, h, imageData image), icc)) . fmap (bimap samples iccProfile)

unit_pngSizes :: IO ()
unit_pngSizes = do
  let input = pngFile [ihdr 2048 1024 8 0, idat (B.replicate (1024 * (1 + 2048)) 0), iend]
      decode limit = decodeImage (options defaultLimits (const $ Right (512, 256))) {maxPixels = limit} input
  decode (2048 * 1024) >>= (@?= Right (512, 256)) . fmap (\(_, image, _) -> dimensions image)
  decode (2048 * 1024 - 1) >>= (@?= Left "image is too large") . void
  suiteImage <- B.readFile $ pngDir </> "basn2c08.png"
  let sized size = fmap (dimensions . fst) <$> sandboxedWith defaultLimits size suiteImage
  sized (const $ Left "image does not fit") >>= (@?= Left "image does not fit")
  forM_ [(0, 32), (32, 0), (33, 32), (32, 33)] \size -> sized (const $ Right size) >>= (@?= Left "invalid decode options")
  sized (\(w, h) -> Right (w `div` 2, h)) >>= (@?= Right (16, 32))
  sandboxedWith defaultLimits Right (pngFile [ihdr 16384 16384 16 6, idat (B.replicate 2 0), iend]) >>= (@?= Left "image is too large") . void

unit_pngScaledMemory :: IO ()
unit_pngScaledMemory = forM_ cases \(input, size, refusedMB, decodedMB) -> do
  let decode memory = fmap (dimensions . fst) <$> sandboxedWith defaultLimits {memoryLimitMB = memory} (const $ Right size) input
  decode decodedMB >>= (@?= Right size)
  decode refusedMB >>= (@?= Left "image is too large")
  where
    cases =
      [ (blank, (2048, 2048), 16, 64)
      , (blank, (1024, 1024), 2, 16)
      , (blankInterlaced, (2048, 2048), 16, 64)
      , (blankInterlaced, (1024, 1024), 16, 64)
      ]
    blank = pngFile [ihdr 2048 2048 8 6, idat (B.replicate (2048 * (1 + 2048 * 4)) 0), iend]
    blankInterlaced = pngFile [interlaced (ihdr 2048 2048 8 6), idat (B.replicate (adam7Bytes 2048 2048 4) 0), iend]

unit_webpConformance :: IO ()
unit_webpConformance = do
  sums <- webpSums
  let files = conformanceFiles sums
  length files @?= 96
  forM_ files \file ->
    webpTestFile file >>= sandboxedWith defaultLimits Right >>= \case
      Right (image, _) | Just (ext, netpbm) <- netpbmFile image -> assertEqual file (lookup (file <> ext) sums) (Just $ md5Hex netpbm)
      Right _ -> assertFailure $ file <> ": decoded neither as RGB8 nor as RGBA8"
      Left e -> assertFailure $ file <> ": " <> e

unit_webpSources :: IO ()
unit_webpSources =
  forM_ [("tall-lossless.webp", "tall-lossless.pam", fmap snd . netpbmFile), ("tall-lossy-alpha.webp", "tall-lossy-alpha.pgm", alphaFile)] \(file, source, decodedFile) -> do
    expected <- webpTestFile source
    webpTestFile file >>= sandboxedWith defaultLimits Right >>= \case
      Right (image, _) -> assertBool (file <> ": decoded pixels differ from " <> source) $ decodedFile image == Just expected
      Left e -> assertFailure $ file <> ": " <> e

unit_webpScaledSources :: IO ()
unit_webpScaledSources =
  forM_ [("tall-lossless.webp", premultiplied), ("tall-lossy-alpha.webp", \(PixelRGBA8 _ _ _ a) -> [fromIntegral a])] \(file, samplesOf) -> do
    webp <- webpTestFile file
    Right (ImageRGBA8 full, _) <- sandboxedWith defaultLimits Right webp
    Right (ImageRGBA8 half, _) <- sandboxedWith defaultLimits (\(w, h) -> Right (w `div` 2, h `div` 2)) webp
    (imageWidth half, imageHeight half) @?= (imageWidth full `div` 2, imageHeight full `div` 2)
    let average x y = map ((/ 4) . sum) $ transpose [samplesOf $ pixelAt full (2 * x + i) (2 * y + j) | i <- [0, 1], j <- [0, 1]]
        differences = [abs (e - d) | y <- [0 .. imageHeight half - 1], x <- [0 .. imageWidth half - 1], (e, d) <- zip (average x y) (samplesOf $ pixelAt half x y)]
    assertBool (file <> ": scaled samples differ from the averages of the full decode by more than 2") $ all (<= 2) differences
  where
    premultiplied (PixelRGBA8 r g b a) = [fromIntegral c * fromIntegral a / 255 | c <- [r, g, b]] <> [fromIntegral a :: Double]

unit_webpAnimation :: IO ()
unit_webpAnimation = do
  still <- webpTestFile "test.webp"
  small <- webpTestFile "small_31x13.webp"
  Right (ImageRGB8 frame, _) <- sandboxedWith defaultLimits Right still
  let webp = animation (160, 150) [((16, 8), (128, 128), still), ((0, 0), (31, 13), small)]
      expected = generateImage (canvasPixel frame) 160 150
      canvasPixel img x y
        | x >= 16 && x < 144 && y >= 8 && y < 136, PixelRGB8 r g b <- pixelAt img (x - 16) (y - 8) = PixelRGBA8 r g b 255
        | otherwise = PixelRGBA8 0 0 0 0
  sandboxedWith defaultLimits Right webp >>= (@?= Right ("RGBA8", 160, 150, imageData expected)) . fmap (samples . fst)

unit_webpScaledAnimation :: IO ()
unit_webpScaledAnimation = do
  small <- webpTestFile "small_31x13.webp"
  let webp = animation (37, 13) [((2, 0), (31, 13), small)]
  Right (ImageRGBA8 canvas, _) <- sandboxedWith defaultLimits (const $ Right (19, 7)) webp
  (imageWidth canvas, imageHeight canvas) @?= (19, 7)
  [a | y <- [0 .. 6], x <- [0 .. 18], let PixelRGBA8 _ _ _ a = pixelAt canvas x y] @?= [if x >= 1 && x <= 16 then 255 else 0 | _ <- [0 .. 6 :: Int], x <- [0 .. 18 :: Int]]

unit_webpMetadata :: IO ()
unit_webpMetadata = do
  still <- webpTestFile "test.webp"
  let profile = B.pack $ take 1001 $ cycle [0 .. 255]
      payload = B.pack $ take 101 $ cycle [255, 254 .. 0]
      webp flags = riff [vp8x flags (128, 128), chunk "ICCP" profile, B.drop 12 still, chunk "EXIF" payload]
  forM_ [(webp 0x28, Metadata (Just profile) (Just payload)), (webp 0, Metadata Nothing Nothing), (still, Metadata Nothing Nothing)] \(input, expected) -> do
    sandboxedWith defaultLimits Right input >>= (@?= Right expected) . fmap snd
    frames <- either assertFailure pure =<< openFrames (options defaultLimits Right) (const Still) input
    framesMetadata frames @?= expected
    closeFrames frames

unit_webpLimits :: IO ()
unit_webpLimits = do
  small <- webpTestFile "small_1x1.webp"
  lossless <- webpTestFile "tall-lossless.webp"
  lossyAlpha <- webpTestFile "tall-lossy-alpha.webp"
  let canvas size = animation size [((0, 0), (1, 1), small)]
      cases =
        [ (canvas (512, 512), "512x512 canvas of a lossy frame", 2, 16)
        , (lossless, "1024x4096 lossless image", 16, 64)
        , (lossyAlpha, "1024x4096 lossy image with alpha", 16, 64)
        ]
  forM_ cases \(webp, image, refusedMB, decodedMB) -> do
    sandboxedWith defaultLimits {memoryLimitMB = decodedMB} Right webp >>= assertBool (image <> " refused within " <> show decodedMB <> " MiB") . isRight
    sandboxedWith defaultLimits {memoryLimitMB = refusedMB} Right webp >>= (@?= Left "image is too large") . void
  sandboxedWith defaultLimits Right (canvas (16385, 16)) >>= (@?= Left "image side exceeds 16384") . void
  sandboxedWith defaultLimits {memoryLimitMB = 0} Right small >>= (@?= Left "invalid argument") . void
  sandboxedWith defaultLimits (const $ Left "size refused") small >>= (@?= Left "size refused") . void
  forM_ [(0, 1), (1, 0), (2, 1), (1, 2)] \size ->
    sandboxedWith defaultLimits (const $ Right size) small >>= (@?= Left "invalid decode options") . void
  sandboxedWith defaultLimits (const $ Right (4, 16)) lossless >>= assertBool "1024x4096 image refused at 4x16" . isRight
  forM_ [(3, 16), (4, 15)] \size ->
    sandboxedWith defaultLimits (const $ Right size) lossless >>= (@?= Left "invalid decode options") . void

unit_webpMemory :: IO ()
unit_webpMemory = do
  small <- webpTestFile "small_1x1.webp"
  let chunks = riff $ [vp8x 0 (1, 1)] <> replicate 1000000 (chunk "ABCD" "") <> [B.drop 12 small]
      decode memoryMB webp = decoded <$> decodeImageCounted unlimitedBudget (options defaultLimits {memoryLimitMB = memoryMB, timeoutMs = 0} Right) webp
      cases =
        [ (huffmanGroups 65536, "65536 Huffman groups", 256, 1024)
        , (chunks, "1000000 chunks", 16, 256)
        ]
  forM_ cases \(webp, image, refusedMB, decodedMB) -> do
    decode refusedMB webp >>= (@?= Left "image is too large") . void
    decode decodedMB webp >>= assertBool (image <> " refused within " <> show decodedMB <> " MiB") . isRight

unit_webpMalformed :: IO ()
unit_webpMalformed = do
  still <- webpTestFile "test.webp"
  let riffSizeAbove = B.take 4 still <> le 4 (B.length still - 7) <> B.drop 8 still
      notWebp = "RIFF" <> le 4 24 <> "WAVEfmt " <> B.replicate 16 0
      refused message input = sandboxedWith defaultLimits Right input >>= (@?= Left message) . void
  forM_ (["", notWebp] <> [B.take n still | n <- [1 .. 11]]) $ refused "unsupported image format"
  forM_ (riffSizeAbove : [B.take n still | n <- [12 .. B.length still - 1]]) $ refused "invalid WebP container"

unit_bmpSameAsJuicyPixels :: IO ()
unit_bmpSameAsJuicyPixels = forM_ juicyBitmaps \(name, bmp) -> do
  let expected = either error (imageData . JP.convertRGBA8) $ JP.decodeBitmap bmp
  decodeImage (options defaultLimits Right) bmp
    >>= assertEqual name (Right (ImageHeader BMP 37 23 1 1, ("RGBA8", 37, 23, expected), Metadata Nothing Nothing)) . fmap (\(header, image, metadata) -> (header, samples image, metadata))

unit_bmpScaled :: IO ()
unit_bmpScaled = forM_ [("24-bit", JP.encodeBitmap $ photo (64, 48)), ("32-bit with alpha", JP.encodeBitmap $ gradient (64, 48))] \(name, encoded) -> do
  let bmp = BL.toStrict encoded
  Right (ImageRGBA8 full, _) <- sandboxedWith defaultLimits Right bmp
  Right (ImageRGBA8 half, _) <- sandboxedWith defaultLimits (Right . halve) bmp
  let largest = V.maximum $ halfDifferences 64 (premultipliedSamples $ imageData full) (premultipliedSamples $ imageData half)
  assertBool (name <> ": samples at half size differ from the averages of the full decode by up to " <> show largest) $ largest <= 2

unit_bmpMalformed :: IO ()
unit_bmpMalformed = do
  let bmp = BL.toStrict $ JP.encodeBitmap $ photo (37, 23)
      refused message input = sandboxedWith defaultLimits Right input >>= (@?= Left message) . void
  forM_ [B.take n bmp | n <- [0 .. B.length bmp - 1]] \input ->
    sandboxedWith defaultLimits Right input >>= assertBool ("BMP truncated to " <> show (B.length input) <> " bytes decoded") . isLeft
  refused "unsupported image format" $ B.drop 14 bmp
  refused "bmp: truncated input" "BM"
  refused "no image in BMP" $ bitmap (bitmapInfo (0, 1) 24 0 0) "" ""
  refused "image side exceeds 16384" $ bitmap (bitmapInfo (16385, 1) 24 0 0) "" ""
  refused "bmp: unsupported BMP file" $ bitmap (bitmapInfo (1, 1) 0 4 0) "" ""
  void <$> openFrames (options defaultLimits Right) (const Animation) bmp >>= (@?= Left "invalid decode options")

unit_bmpFromDib :: IO ()
unit_bmpFromDib = forM_ (juicyBitmaps <> craftedBitmaps <> [("JPEG", bitmap (bitmapInfo (1, 1) 0 4 0) "" "")]) \(name, bmp) -> assertEqual name bmp $ bmpFromDib $ B.drop 14 bmp

unit_bmpLimits :: IO ()
unit_bmpLimits = do
  let bmp = BL.toStrict $ JP.encodeBitmap $ photo (4096, 2048)
  sandboxedWith defaultLimits {memoryLimitMB = 32} Right bmp >>= (@?= Left "image is too large") . void
  sandboxedWith defaultLimits Right bmp >>= assertBool "4096x2048 BMP refused within 256 MiB" . isRight
  decodeImage (options defaultLimits Right) {maxPixels = 4096 * 2048 - 1} bmp >>= (@?= Left "image is too large") . void
  sandboxedWith defaultLimits {timeoutMs = 1} Right bmp >>= (@?= Left "deadline exceeded") . void
  counted <- decodeImageCounted defaultBudget {base = 1000, perByte = 0, perPixel = const 0} (options defaultLimits Right) bmp
  void (decoded counted) @?= Left "budget exceeded"

unit_tiffSameAsJuicyPixels :: IO ()
unit_tiffSameAsJuicyPixels = forM_ juicyTiffs \(name, tiff) -> do
  let expected = either error premultipliedImage $ JP.decodeTiff tiff
  decodeImage (options defaultLimits Right) tiff
    >>= assertEqual name (Right (ImageHeader TIFF 37 23 1 1, "RGBA8", expected, Metadata Nothing (Just $ tiffFirstDirectory tiff))) . fmap \(header, image, metadata) ->
      let (layout, _, _, _) = samples image in (header, layout, premultipliedImage image, metadata)

unit_tiffLayouts :: IO ()
unit_tiffLayouts = forM_ craftedTiffs \(name, (w, h), tiff, expected) ->
  decodeImage (options defaultLimits Right) tiff
    >>= assertEqual name (Right (ImageHeader TIFF w h 1 1, V.fromList expected, Metadata Nothing (Just $ tiffFirstDirectory tiff))) . fmap \(header, image, metadata) ->
      (header, premultipliedImage image, metadata)

unit_tiffScaled :: IO ()
unit_tiffScaled = forM_ [("24-bit", JP.encodeTiff $ photo (64, 48)), ("32-bit with alpha", JP.encodeTiff $ gradient (64, 48)), ("8-bit grey with alpha", JP.encodeTiff $ greyAlpha (64, 48))] \(name, encoded) -> do
  let tiff = BL.toStrict encoded
  Right (ImageRGBA8 full, _) <- sandboxedWith defaultLimits Right tiff
  Right (ImageRGBA8 half, _) <- sandboxedWith defaultLimits (Right . halve) tiff
  let largest = V.maximum $ halfDifferences 64 (premultipliedSamples $ imageData full) (premultipliedSamples $ imageData half)
  assertBool (name <> ": samples at half size differ from the averages of the full decode by up to " <> show largest) $ largest <= 2

unit_tiffMetadata :: IO ()
unit_tiffMetadata = do
  let profile = B.pack $ take 3001 $ cycle [0 .. 255]
      integers = tiffFile LittleEndian strips (rgbTags <> [profileTag profile]) [B.pack rgbSamples]
      floats = tiffFile LittleEndian strips (floatTags (3, 2) [32, 32, 32] 2 <> [profileTag profile]) [float32Samples LittleEndian $ map ((/ 255) . fromIntegral) rgbSamples]
  forM_ [integers, floats] \tiff -> do
    let expected = Metadata (Just profile) (Just $ tiffFirstDirectory tiff)
    sandboxedWith defaultLimits Right tiff >>= (@?= Right expected) . fmap snd
    frames <- either assertFailure pure =<< openFrames (options defaultLimits Right) (const Still) tiff
    framesMetadata frames @?= expected
    closeFrames frames

unit_tiffProfileBeyondMemoryLimit :: IO ()
unit_tiffProfileBeyondMemoryLimit = do
  let profile = B.replicate (4 * 1048576 - 4096) 0
      tiff tags = tiffFile LittleEndian strips (basicTags (512, 512) [8, 8, 8] 2 <> tags) [B.replicate (512 * 512 * 3) 0]
      withProfile = tiff [profileTag profile]
      decode memory = fmap (fmap \(image, Metadata {iccProfile}) -> (samples image, iccProfile)) . sandboxedWith defaultLimits {memoryLimitMB = memory} Right
  (pixels, _) <- decode 256 (tiff []) >>= either assertFailure pure
  outcomes <- forM [2 .. 32] \memory -> fmap (bimap (== pixels) (fmap (== profile))) <$> decode memory withProfile
  map NE.head (NE.group outcomes) @?= [Left "image is too large", Right (True, Nothing), Right (True, Just True)]

unit_tiffJpeg :: IO ()
unit_tiffJpeg = do
  colour <- encodeRGB 90 Nothing $ photo (32, 16)
  let grey = BL.toStrict $ encodeDirectJpegAtQualityWithMetadata 90 mempty (generateImage (\x y -> fromIntegral (x * 5 + y * 3)) 37 23 :: Image Pixel8)
      cases = [("JPEG YCbCr", colour, (32, 16), basicTags (32, 16) [8, 8, 8] 6 <> [(530, 3, [2, 2])]), ("JPEG grey", grey, (37, 23), basicTags (37, 23) [8] 1)]
  forM_ cases \(name, jpeg, (w, h), tags) -> do
    (jpegImage, _) <- either assertFailure pure =<< sandboxedWith defaultLimits Right jpeg
    let tiff = tiffFile LittleEndian strips (tags <> [(259, 3, [7])]) [jpeg]
    decodeImage (options defaultLimits Right) tiff
      >>= assertEqual name (Right (ImageHeader TIFF w h 1 1, premultipliedImage jpegImage, Metadata Nothing (Just $ tiffFirstDirectory tiff))) . fmap \(header, image, metadata) ->
        (header, premultipliedImage image, metadata)

unit_tiffFax :: IO ()
unit_tiffFax = forM_ ["testfax3_bug54_1dnoEOL.tif", "testfax3_bug_513.tiff", "testfax4.tiff"] \name -> do
  reference <- B.readFile $ tiffDir </> "refs" </> "o-" <> takeBaseName name <> ".tiff"
  fax <- B.readFile $ tiffDir </> "images" </> name
  expected <- either assertFailure (pure . digest) =<< sandboxedWith defaultLimits Right reference
  fmap digest <$> sandboxedWith defaultLimits Right fax >>= assertEqual name (Right expected)
  where
    digest (image, _) = let (layout, w, h, v) = samples image in (layout, w, h, md5Hex $ bytes v)

unit_tiffMalformed :: IO ()
unit_tiffMalformed = do
  let grey = tiffFile LittleEndian strips (basicTags (3, 2) [8] 1) [B.pack [1 .. 6]]
      entriesEnd = 8 + 6 + 2 + 12 * 7
      refused message input = sandboxedWith defaultLimits Right input >>= (@?= Left message) . void
  Right (full, _) <- sandboxedWith defaultLimits Right grey
  forM_ [B.take n grey | n <- [0 .. entriesEnd - 1]] \input ->
    sandboxedWith defaultLimits Right input >>= assertBool ("TIFF truncated to " <> show (B.length input) <> " bytes decoded") . isLeft
  forM_ [B.take n grey | n <- [entriesEnd .. B.length grey - 1]] \input ->
    fmap (samples . fst) <$> sandboxedWith defaultLimits Right input >>= assertEqual ("TIFF without " <> show (B.length grey - B.length input) <> " bytes of its next directory offset") (Right $ samples full)
  refused "unsupported image format" "II*"
  refused "unsupported image format" $ "II+\0" <> B.drop 4 grey
  refused "tiff: Cannot read TIFF header" "II*\0"
  refused "image side exceeds 16384" $ tiffFile LittleEndian strips (basicTags (16385, 1) [8] 1) [B.replicate 16385 0]
  refused "unsupported floating-point sample size" $ tiffFile LittleEndian strips (floatTags (3, 2) [64] 1) [B.replicate 48 0]
  refused "unsupported floating-point photometric interpretation" $ tiffFile LittleEndian strips (floatTags (3, 2) [32, 32, 32, 32] 5) [B.replicate 96 0]
  forM_ [34925, 50000] \compression ->
    refused "Sorry, requested compression method is not configured" $ tiffFile LittleEndian strips (rgbTags <> [(259, 3, [compression])]) [B.pack rgbSamples]
  refused "ZIPDecode: Decoding error at scanline 0, incorrect header check" $ tiffFile LittleEndian strips (rgbTags <> [(259, 3, [8])]) [B.pack rgbSamples]
  refused "JPEGLib: Not a JPEG file: starts with 0x0a 0x14" $ tiffFile LittleEndian strips (rgbTags <> [(259, 3, [7])]) [B.pack rgbSamples]
  void <$> openFrames (options defaultLimits Right) (const Animation) grey >>= (@?= Left "invalid decode options")

unit_tiffLimits :: IO ()
unit_tiffLimits = do
  let tiff = BL.toStrict $ JP.encodeTiff $ photo (4096, 2048)
  sandboxedWith defaultLimits {memoryLimitMB = 32} Right tiff >>= (@?= Left "image is too large") . void
  sandboxedWith defaultLimits Right tiff >>= assertBool "4096x2048 TIFF refused within 256 MiB" . isRight
  decodeImage (options defaultLimits Right) {maxPixels = 4096 * 2048 - 1} tiff >>= (@?= Left "image is too large") . void
  sandboxedWith defaultLimits {timeoutMs = 1} Right tiff >>= (@?= Left "deadline exceeded") . void
  counted <- decodeImageCounted defaultBudget {base = 1000, perByte = 0, perPixel = const 0} (options defaultLimits Right) tiff
  void (decoded counted) @?= Left "budget exceeded"

unit_colourProfiles :: IO ()
unit_colourProfiles = do
  vec <- webpTestFile "lossless_vec_1_1.webp"
  small <- webpTestFile "small_31x13.webp"
  rgbJpeg <- encodeRGB 95 Nothing $ photo (37, 23)
  let grey = generateImage (\x y -> fromIntegral (x * 5 + y * 3)) 37 23 :: Image Pixel8
      png colorType v = \profile -> pngFile $ [ihdr 37 23 8 colorType] <> map iccp (maybeToList profile) <> [idat $ rows (V.length v `div` 23) v, iend]
      rows stride v = B.concat [B.cons 0 $ bytes $ V.slice (y * stride) stride v | y <- [0 .. 22]]
      tiff profile = tiffFile LittleEndian strips (basicTags (37, 23) [8, 8, 8] 2 <> map profileTag (maybeToList profile)) [bytes $ imageData $ photo (37, 23)]
      jpeg base = maybe base \profile -> insertJpegSegments [(0xE2, "ICC_PROFILE\0\1\1" <> profile)] base
      webp base = maybe base (`webpWithIcc` base)
      rgb =
        [ ("PNG", png 2 $ imageData $ photo (37, 23))
        , ("PNG with alpha", png 6 $ imageData $ gradient (37, 23))
        , ("TIFF", tiff)
        , ("JPEG", jpeg rgbJpeg)
        , ("WebP", webp $ riff [vp8x 0 (16, 16), B.drop 12 vec])
        ]
      greys = [("grey PNG", png 0 $ imageData grey), ("grey JPEG", jpeg $ BL.toStrict $ encodeDirectJpegAtQualityWithMetadata 95 mempty grey)]
      adobeRgb = rgbProfile (gammaCurve 0x23300) [(0x9C18, 0x4FA5, 0x04FC), (0x348D, 0xA02C, 0x0F95), (0x2631, 0x102F, 0xBE9C)]
      decodeBoth name input = do
        (_, image, metadata) <- either (assertFailure . ((name <> ": ") <>)) pure =<< decodeImage (options defaultLimits Right) input
        frames <- either (assertFailure . ((name <> ": ") <>)) pure =<< openFrames (options defaultLimits Right) (const Still) input
        frame <- readFrame frames PremultipliedRGBA (dimensions image)
        closeFrames frames
        assertEqual (name <> ": metadata of the frames") metadata (framesMetadata frames)
        assertEqual (name <> ": the frame") (Right (premultipliedImage image, 0)) frame
        pure (samples image, iccProfile metadata)
      converted (name, input) profile target = do
        (base, _) <- decodeBoth name $ input Nothing
        (actual, output) <- decodeBoth name $ input $ Just profile
        out <- maybe (assertFailure $ name <> ": no output profile") pure output
        target out
        assertConverted name profile out base actual
      kept (name, input) profile = do
        (base, _) <- decodeBoth name $ input Nothing
        decodeBoth name (input $ Just profile) >>= (@?= (base, Just profile))
      colorantsOf colorants out = colorantValues out @?= Just colorants
      greyOutput out = B.take 4 (B.drop 16 out) @?= "GRAY"
  forM_ rgb \input -> do
    converted input adobeRgb $ colorantsOf displayP3Colorants
    converted input (rgbProfile (gammaCurve 0x26666) srgbColorants) $ colorantsOf srgbColorants
    kept input $ rgbProfile srgbCurve srgbColorants
    kept input $ rgbProfile srgbCurve displayP3Colorants
  forM_ greys \input -> do
    converted input (iccBytes "GRAY" [("kTRC", gammaCurve 0x23333)]) greyOutput
    kept input $ iccBytes "GRAY" [("kTRC", srgbCurve)]
  let animated = webpAnimation 0 (31, 13) [((0, 0), (31, 13), 0, duration, B.drop 12 small) | duration <- [100, 200]]
  (_, plain) <- either assertFailure pure =<< sandboxFrames id animated
  (_, shown) <- either assertFailure pure =<< sandboxFrames id (webpWithIcc adobeRgb animated)
  opened <- either assertFailure pure =<< openFrames (options defaultLimits Right) (const Animation) (webpWithIcc adobeRgb animated)
  closeFrames opened
  out <- maybe (assertFailure "animated WebP: no output profile") pure $ iccProfile $ framesMetadata opened
  colorantsOf displayP3Colorants out
  map snd shown @?= map snd plain
  forM_ (zip plain shown) \((base, _), (actual, _)) -> assertConverted "animated WebP" adobeRgb out ("RGBA8", 31, 13, base) ("RGBA8", 31, 13, actual)

unit_limits :: IO ()
unit_limits = do
  png <- largePng
  sandboxedWith defaultLimits {memoryLimitMB = 16} Right png >>= (@?= Left "image is too large") . void
  sandboxedWith defaultLimits Right png >>= assertBool "decoded within 256 MiB" . not . isLeft
  progressive <- encodeRGB 90 Nothing $ generateImage (\x y -> PixelRGB8 (fromIntegral x) (fromIntegral y) (fromIntegral $ x + y)) 3000 1500
  sandboxedWith defaultLimits {memoryLimitMB = 16} Right progressive >>= (@?= Left "image is too large") . void
  sandboxedWith defaultLimits Right progressive >>= assertBool "progressive JPEG decoded within 256 MiB" . not . isLeft
  sandboxedWith defaultLimits {timeoutMs = 1} Right png >>= (@?= Left "deadline exceeded") . void
  counted <- decodeImageCounted defaultBudget {base = 1000, perByte = 0, perPixel = const 0} (options defaultLimits Right) png
  void (decoded counted) @?= Left "budget exceeded"
  sandboxedWith defaultLimits (\(w, h) -> Right (w + 1, h)) png >>= (@?= Left "invalid decode options") . void
  jpeg <- B.readFile $ jpegDir </> "testorig.jpg"
  sandboxedWith defaultLimits (\(w, h) -> Right (w - 1, h)) jpeg >>= (@?= Left "invalid decode options") . void
  decodeImage (options defaultLimits Right) {maxPixels = maxBound} (jpegOfSize (37838, 37838) jpeg) >>= (@?= Left "image is too large") . void
  sandboxedWith defaultLimits Right "\0\0\1\0" >>= (@?= Left "unsupported image format") . void
  ok <- decodeImageCounted defaultBudget (options defaultLimits Right) jpeg
  assertBool "iterations counted" $ iterations ok > 0
  (\(header, _, _) -> header) <$> decoded ok @?= Right (ImageHeader JPEG 227 149 1 1)

unit_traps :: IO ()
unit_traps = do
  loadSandboxByte defaultLimits {memoryLimitMB = 16} 0 >>= (@?= Right 0)
  loadSandboxByte defaultLimits {memoryLimitMB = 16} maxBound >>= (@?= Left "sandbox trap 1")
  treeSandbox defaultLimits {memoryLimitMB = 16} maxBound 200 >>= (@?= Left "sandbox trap 10")
  trapAfterFailures defaultLimits {memoryLimitMB = 16} (flipByte 32 $ pngFile [ihdr 16 16 8 0, idat (B.replicate (16 * 17) 0), iend]) >>= (@?= Left "sandbox trap 1")

unit_moduleOutputChecks :: IO ()
unit_moduleOutputChecks = do
  header [0, 1, 100, 200, 1, 1] "" >>= (@?= Right (ImageHeader JPEG 100 200 1 1))
  header [0, 4, 100, 200, 3, 0] "" >>= (@?= Right (ImageHeader GIF 100 200 3 0))
  header [0, 4, 100, 200, 3, 65536] "" >>= (@?= Right (ImageHeader GIF 100 200 3 65536))
  header [0, 5, 100, 200, 1, 1] "" >>= (@?= Right (ImageHeader BMP 100 200 1 1))
  header [0, 6, 100, 200, 1, 1] "" >>= (@?= Right (ImageHeader TIFF 100 200 1 1))
  header [at + 24, 1, 1, 1, 1, 1] "unsupported image format\0" >>= (@?= Left "unsupported image format")
  forM_
    [[0, 0, 1, 1, 1, 1], [0, 7, 1, 1, 1, 1], [0, 3, 0, 1, 1, 1], [0, 3, 65536, 1, 1, 1], [0, 3, 1, 0, 1, 1], [0, 3, 1, 65536, 1, 1], [0, 4, 1, 1, 0, 1], [0, 4, 1, 1, 3, 65537], [maxBound, 1, 1, 1, 1, 1], [at + 24, 1, 1, 1, 1, 1]]
    \fields -> header fields "\0" >>= (@?= Left "invalid sandbox output")
  readSandboxHeader limits maxBound (words32 [0, 1, 1, 1, 1, 1]) >>= (@?= Left "invalid sandbox output")
  forM_ [(1, 1), (1, 2), (1, 4), (2, 2), (2, 3), (3, 2), (3, 3), (4, 3), (5, 3), (6, 3)] \(format, layout) ->
    output 0 format (2, 3) [0, 2, 3, layout, pixels, 0, 0, 0, 0] "" >>= (@?= Right ())
  output 16 3 (2, 3) [0, 2, 3, 2, pixels, pixels, 16, pixels, 16] "" >>= (@?= Right ())
  output 0 1 (2, 3) [at + 36, 2, 3, 2, pixels, 0, 0, 0, 0] "invalid decode options\0" >>= (@?= Left "invalid decode options")
  forM_
    [ (0, 1, (2, 3), [0, 2, 3, 3, pixels, 0, 0, 0, 0])
    , (0, 2, (2, 3), [0, 2, 3, 1, pixels, 0, 0, 0, 0])
    , (0, 2, (2, 3), [0, 2, 3, 4, pixels, 0, 0, 0, 0])
    , (0, 3, (2, 3), [0, 2, 3, 1, pixels, 0, 0, 0, 0])
    , (0, 3, (2, 3), [0, 2, 3, 4, pixels, 0, 0, 0, 0])
    , (0, 4, (2, 3), [0, 2, 3, 1, pixels, 0, 0, 0, 0])
    , (0, 4, (2, 3), [0, 2, 3, 2, pixels, 0, 0, 0, 0])
    , (0, 4, (2, 3), [0, 2, 3, 4, pixels, 0, 0, 0, 0])
    , (0, 5, (2, 3), [0, 2, 3, 1, pixels, 0, 0, 0, 0])
    , (0, 5, (2, 3), [0, 2, 3, 2, pixels, 0, 0, 0, 0])
    , (0, 5, (2, 3), [0, 2, 3, 4, pixels, 0, 0, 0, 0])
    , (0, 6, (2, 3), [0, 2, 3, 1, pixels, 0, 0, 0, 0])
    , (0, 6, (2, 3), [0, 2, 3, 2, pixels, 0, 0, 0, 0])
    , (0, 6, (2, 3), [0, 2, 3, 4, pixels, 0, 0, 0, 0])
    , (0, 1, (2, 3), [0, 2, 3, 0, pixels, 0, 0, 0, 0])
    , (0, 1, (2, 3), [0, 2, 3, 5, pixels, 0, 0, 0, 0])
    , (0, 2, (3, 3), [0, 2, 3, 2, pixels, 0, 0, 0, 0])
    , (0, 2, (2, 2), [0, 2, 3, 2, pixels, 0, 0, 0, 0])
    , (0, 2, (2, 3), [0, 2, 3, 2, maxBound - 8, 0, 0, 0, 0])
    , (0, 3, (65535, 65535), [0, 65535, 65535, 3, pixels, 0, 0, 0, 0])
    , (0, 2, (2, 3), [0, 2, 3, 2, pixels, pixels, 64 * 1048576 + 1, 0, 0])
    , (0, 2, (2, 3), [0, 2, 3, 2, pixels, maxBound, 16, 0, 0])
    , (15, 3, (2, 3), [0, 2, 3, 2, pixels, 0, 0, pixels, 16])
    , (16, 3, (2, 3), [0, 2, 3, 2, pixels, 0, 0, maxBound, 16])
    , (0, 1, (2, 3), [maxBound, 2, 3, 2, pixels, 0, 0, 0, 0])
    , (0, 1, (2, 3), [at + 36, 2, 3, 2, pixels, 0, 0, 0, 0])
    ]
    \(size, format, request, fields) -> output size format request fields "\0" >>= (@?= Left "invalid sandbox output")
  readSandboxOutput limits 0 2 (2, 3) maxBound (words32 [0, 2, 3, 2, pixels, 0, 0, 0, 0]) >>= (@?= Left "invalid sandbox output")
  forM_ [(0, [0, 0, 0, 0, 0, 0]), (0, [0, 1, 0, 0, 0, 0]), (16, [0, 1, pixels, 16, pixels, 16])] \(size, fields) -> start size fields "" >>= (@?= Right ())
  start 0 [at + 24, 0, 0, 0, 0, 0] "invalid WebP frame\0" >>= (@?= Left "invalid WebP frame")
  forM_
    [ (0, [0, 2, 0, 0, 0, 0])
    , (0, [0, 0, maxBound, 16, 0, 0])
    , (0, [0, 0, pixels, 64 * 1048576 + 1, 0, 0])
    , (15, [0, 0, 0, 0, pixels, 16])
    , (16, [0, 0, 0, 0, maxBound, 16])
    , (0, [maxBound, 0, 0, 0, 0, 0])
    , (0, [at + 24, 0, 0, 0, 0, 0])
    ]
    \(size, fields) -> start size fields "\0" >>= (@?= Left "invalid sandbox output")
  readSandboxStart limits 0 maxBound (words32 [0, 0, 0, 0, 0, 0]) >>= (@?= Left "invalid sandbox output")
  frame (2, 3) [0, 2, 3, pixels, 40] "" >>= (@?= Right ())
  frame (2, 3) [0, 2, 3, pixels, 16777215] "" >>= (@?= Right ())
  frame (2, 3) [at + 20, 2, 3, pixels, 40] "bad code\0" >>= (@?= Left "bad code")
  forM_
    [ ((2, 3), [0, 3, 3, pixels, 40])
    , ((2, 3), [0, 2, 2, pixels, 40])
    , ((2, 3), [0, 2, 3, maxBound - 8, 40])
    , ((2, 3), [0, 2, 3, pixels, 16777216])
    , ((1024, 1024), [0, 1024, 1024, pixels, 40])
    , ((2, 3), [maxBound, 2, 3, pixels, 40])
    , ((2, 3), [at + 20, 2, 3, pixels, 40])
    ]
    \(size, fields) -> frame size fields "\0" >>= (@?= Left "invalid sandbox output")
  readSandboxFrame limits (2, 3) maxBound (words32 [0, 2, 3, pixels, 40]) >>= (@?= Left "invalid sandbox output")
  where
    limits = defaultLimits {memoryLimitMB = 16}
    at = 65536
    pixels = at + 64
    header fields text = readSandboxHeader limits at (words32 fields <> text)
    output size format request fields text = readSandboxOutput limits size format request at (words32 fields <> text)
    start size fields text = readSandboxStart limits size at (words32 fields <> text)
    frame size fields text = readSandboxFrame limits size at (words32 fields <> text)
    words32 = foldMap (le 4 . fromIntegral)

unit_mediaMp4 :: IO ()
unit_mediaMp4 = do
  let movie = moov 1000 2500 [videoTrak rotation0 (320, 240) "avc1", audioTrak $ mp4a 0 0x40 aacLC]
      expected = Right (Media MP4 (Just 2500) [videoOf "avc1" 320 240 Rotation0, audioOf "mp4a.40.2"])
  readMediaBytes (ftyp <> movie <> mdat 1000) >>= (@?= expected)
  readMediaBytes (ftyp <> mdat 1000 <> movie) >>= (@?= expected)
  readMediaBytes (ftyp <> box "free" "" <> movie) >>= (@?= expected)
  readMediaBytes (ftyp <> moov 600 1500 [audioTrak $ mp4a 0 0x40 aacLC]) >>= (@?= Right (Media MP4 (Just 2500) [audioOf "mp4a.40.2"]))
  readMediaBytes (ftyp <> moov 90000 0 [videoTrakWith 0 rotation0 (1920, 1080) "hvc1"]) >>= (@?= Right (Media MP4 Nothing [videoOf "hvc1" 1920 1080 Rotation0]))

unit_mediaMp4HeaderAfterData :: IO ()
unit_mediaMp4HeaderAfterData = do
  let movie = moov 1000 61000 [videoTrak rotation0 (1280, 720) "avc1"]
      expected = Right (Media MP4 (Just 61000) [videoOf "avc1" 1280 720 Rotation0])
      largeMdat = be 4 1 <> "mdat" <> be 8 (16 + 8 * 1048576) <> B.replicate (8 * 1048576) 0
  (r, requested) <- readMediaCounted (ftyp <> mdat (8 * 1048576) <> movie)
  r @?= expected
  assertBool ("requested " <> show requested <> " bytes") $ requested < 256 * 1024
  (r', requested') <- readMediaCounted (ftyp <> largeMdat <> movie)
  r' @?= expected
  assertBool ("requested " <> show requested' <> " bytes") $ requested' < 256 * 1024

unit_mediaMp4Rotation :: IO ()
unit_mediaMp4Rotation = do
  shown <- forM matrices \(matrix, _) -> readMediaBytes (ftyp <> moov 1000 1000 [videoTrak matrix (1920, 1080) "avc1"])
  shown @?= [Right (Media MP4 (Just 1000) [videoOf "avc1" 1920 1080 rotation']) | (_, rotation') <- matrices]
  where
    matrices =
      [ (rotation0, Rotation0)
      , (rotation90, Rotation90)
      , (rotation180, Rotation180)
      , (rotation270, Rotation270)
      , (affine 0 0x10000 0x10000 0, Rotation90)
      , (affine 0 (-0x10000) (-0x10000) 0, Rotation270)
      , (affine 0x10000 0 0 (-0x10000), Rotation180)
      , (affine 0 0x8000 (-0x8000) 0, Rotation0)
      , (affine (-0x10000) 0 0 0x10000, Rotation0)
      , (affine 0 0x10000 (-0x8000) 0, Rotation0)
      ]
    affine a b c d = [a, b, 0, c, d, 0, 0, 0, 0x40000000]

unit_mediaMp4Duration :: IO ()
unit_mediaMp4Duration = do
  let track = videoTrak rotation0 (64, 48) "avc1"
      fragmented ts total = box "moov" $ mvhdBox ts 0 <> track <> box "mvex" (box "mehd" $ "\0\0\0\0" <> be 4 total)
      longMvhd = box "mvhd" $ "\1\0\0\0" <> be 8 0 <> be 8 0 <> be 4 48000 <> be 8 (48000 * 3600) <> B.replicate 80 0
      shown = [videoOf "avc1" 64 48 Rotation0]
  readMediaBytes (ftyp <> fragmented 1000 4321) >>= (@?= Right (Media MP4 (Just 4321) shown))
  readMediaBytes (ftyp <> box "moov" (longMvhd <> track)) >>= (@?= Right (Media MP4 (Just 3600000) shown))
  readMediaBytes (ftyp <> box "moov" (mvhdBox 1000 0xFFFFFFFF <> track)) >>= (@?= Right (Media MP4 (Just 2500) shown))
  readMediaBytes (ftyp <> box "moov" (mvhdBox 1000 0xFFFFFFFF <> track <> audioTrakWith 4000 (mp4a 0 0x40 aacLC) <> textTrakWith 9000)) >>= (@?= Right (Media MP4 (Just 4000) (shown <> [audioOf "mp4a.40.2", textOf "tx3g"])))
  readMediaBytes (ftyp <> box "moov" (mvhdBox 0 0 <> videoTrakWith 0 rotation0 (64, 48) "avc1")) >>= (@?= Right (Media MP4 Nothing shown))

unit_mediaMp4SampleEntries :: IO ()
unit_mediaMp4SampleEntries = do
  readMediaBytes (ftyp <> moov 1000 1000 [videoTrak rotation0 (0, 0) "vp09"]) >>= (@?= Right (Media MP4 (Just 1000) [videoOf "vp09" 64 48 Rotation0]))
  readMediaBytes (ftyp <> moov 1000 1000 [audioTrak $ mp4a 1 0x6B ""]) >>= (@?= Right (Media MP4 (Just 1000) [audioOf "mp4a.6B"]))
  readMediaBytes (ftyp <> moov 1000 1000 [audioTrak $ mp4a 2 0x40 heAacV2]) >>= (@?= Right (Media MP4 (Just 1000) [audioOf "mp4a.40.29"]))
  readMediaBytes (ftyp <> moov 1000 1000 [audioTrak $ mp4a 0 0x40 "\xF9\x40"]) >>= (@?= Right (Media MP4 (Just 1000) [audioOf "mp4a.40.42"]))
  readMediaBytes (ftyp <> moov 1000 1000 [audioTrak $ mp4a 0 0x40 ""]) >>= (@?= Right (Media MP4 (Just 1000) [audioOf "mp4a.40"]))
  readMediaBytes (ftyp <> moov 1000 1000 [audioTrak $ quickTimeMp4a 0x40 aacLC]) >>= (@?= Right (Media MP4 (Just 1000) [audioOf "mp4a.40.2"]))
  readMediaBytes (ftyp <> moov 1000 1000 [audioTrak $ box "Opus" $ B.replicate 28 0]) >>= (@?= Right (Media MP4 (Just 1000) [audioOf "Opus"]))
  readMediaBytes (ftyp <> moov 1000 1000 [audioTrak $ box "mp4a" $ B.replicate 28 0]) >>= (@?= Right (Media MP4 (Just 1000) [audioOf "mp4a"]))

unit_mediaTracks :: IO ()
unit_mediaTracks = do
  readMediaBytes (ftyp <> moov 1000 1000 [textTrak, videoTrak rotation0 (64, 48) "av01", videoTrak rotation90 (32, 32) "avc1", audioTrak $ mp4a 0 0x40 aacLC, audioTrak $ box "Opus" $ B.replicate 28 0, metaTrak])
    >>= (@?= Right (Media MP4 (Just 1000) [textOf "tx3g", videoOf "av01" 64 48 Rotation0, videoOf "avc1" 32 32 Rotation90, audioOf "mp4a.40.2", audioOf "Opus"]))
  readMediaBytes (ftyp <> moov 1000 1000 [trakStsd "vide" (tkhd rotation0 (64, 48)) 1000 $ stsdBox 2 [visualEntry "avc1" (64, 48), visualEntry "mp4v" (64, 48)]])
    >>= (@?= Right (Media MP4 (Just 1000) [videoOf "avc1" 64 48 Rotation0, videoOf "mp4v" 64 48 Rotation0]))
  readMediaBytes (ftyp <> moov 1000 1000 [trakStsd "soun" (tkhd rotation0 (0, 0)) 1000 $ stsdBox 2 [mp4a 0 0x40 aacLC, box "ac-3" $ B.replicate 28 0]])
    >>= (@?= Right (Media MP4 (Just 1000) [audioOf "mp4a.40.2", audioOf "ac-3"]))
  readMediaBytes (ftyp <> moov 1000 1000 [metaTrak]) >>= (@?= Right (Media MP4 (Just 1000) []))
  forM_ ["text", "sbtl", "subt", "clcp", "subp"] \handler ->
    readMediaBytes (ftyp <> moov 1000 1000 [trak handler (tkhd rotation0 (0, 0)) 1000 (box "stpp" $ B.replicate 16 0)]) >>= (@?= Right (Media MP4 (Just 1000) [textOf "stpp"]))
  readMediaBytes (ftyp <> moov 1000 1000 (replicate 32 opus)) >>= (@?= Right (Media MP4 (Just 1000) (replicate 32 $ audioOf "Opus")))
  readMediaBytes (matroskaHeader "webm" <> unknownSegment (ebmlElement 0x1654AE6B entries))
    >>= (@?= Right (Media Matroska Nothing [videoOf "V_VP9" 320 240 Rotation0, audioOf "A_OPUS", audioOf "A_AAC", textOf "S_TEXT/UTF8", audioOf "?"]))
  readMediaBytes (matroskaHeader "webm" <> unknownSegment (ebmlElement 0x1F43B675 $ ebmlUint 0xE7 0)) >>= (@?= Right (Media Matroska Nothing []))
  where
    opus = audioTrak $ box "Opus" $ B.replicate 28 0
    metaTrak = trak "meta" (tkhd rotation0 (0, 0)) 1000 (box "mebx" $ B.replicate 16 0)
    entries =
      matroskaTrack 1 "V_VP9" [(0xB0, 320), (0xBA, 240)]
        <> matroskaTrack 2 "A_OPUS" []
        <> matroskaTrack 2 "A_AAC" []
        <> matroskaTrack 17 "S_TEXT/UTF8" []
        <> matroskaTrack 18 "B_VOBBTN" []
        <> ebmlElement 0xAE (ebmlUint 0x83 2)

unit_mediaMp4RepeatedEntries :: IO ()
unit_mediaMp4RepeatedEntries = do
  shown <-
    mapM
      (readMediaBytes . (ftyp <>) . moov 1000 1000)
      [ [trakStsd "vide" (tkhd rotation0 (64, 48)) 1000 $ stsdBox 3 [visualEntry "avc1" (64, 48), visualEntry "avc1" (32, 24), visualEntry "avc1" (64, 48)]]
      , [trakStsd "vide" (tkhd rotation0 (0, 0)) 1000 $ stsdBox 2 [visualEntry "hvc1" (640, 360), visualEntry "hvc1" (320, 180)]]
      , [trakStsd "soun" (tkhd rotation0 (0, 0)) 1000 $ stsdBox 2 [mp4a 0 0x40 aacLC, mp4a 1 0x40 aacLC]]
      , [trakStsd "soun" (tkhd rotation0 (0, 0)) 1000 $ stsdBox 3 [mp4a 0 0x40 aacLC, mp4a 0 0x40 heAacV2, mp4a 0 0x40 aacLC]]
      , [audioTrak $ mp4a 0 0x40 aacLC, audioTrak $ mp4a 0 0x40 aacLC]
      ]
  shown
    @?= map
      (Right . Media MP4 (Just 1000))
      [ [videoOf "avc1" 64 48 Rotation0]
      , [videoOf "hvc1" 640 360 Rotation0]
      , [audioOf "mp4a.40.2"]
      , [audioOf "mp4a.40.2", audioOf "mp4a.40.29"]
      , [audioOf "mp4a.40.2", audioOf "mp4a.40.2"]
      ]

unit_mediaMatroskaAac :: IO ()
unit_mediaMatroskaAac = do
  shown <- forM configs \(config, _) -> readMediaBytes (matroskaHeader "webm" <> unknownSegment (ebmlElement 0x1654AE6B config))
  shown @?= [Right (Media Matroska Nothing [audioOf codec]) | (_, codec) <- configs]
  where
    configs =
      [ (aac aacLC, "A_AAC.2")
      , (aac "\x2B\x92\x08\x00", "A_AAC.5")
      , (aac heAacV2, "A_AAC.29")
      , (aac "\xF9\x40", "A_AAC.42")
      , (aac "\x0A\x10", "A_AAC.1")
      , (aac "\xF8", "A_AAC")
      , (aac "", "A_AAC")
      , (matroskaTrack 2 "A_AAC" [], "A_AAC")
      , (ebmlElement 0xAE $ ebmlUint 0x83 2 <> ebmlElement 0x86 "A_OPUS" <> ebmlElement 0x63A2 aacLC, "A_OPUS")
      , (ebmlElement 0xAE $ ebmlUint 0x83 2 <> ebmlElement 0x86 "A_AAC/MPEG4/LC" <> ebmlElement 0x63A2 aacLC, "A_AAC/MPEG4/LC")
      ]
    aac config = ebmlElement 0xAE $ ebmlUint 0x83 2 <> ebmlElement 0x86 "A_AAC" <> ebmlElement 0x63A2 config

unit_mediaMatroska :: IO ()
unit_mediaMatroska = do
  let entries = ebmlElement 0x1654AE6B $ matroskaTrack 1 "V_VP9" [(0xB0, 320), (0xBA, 240)] <> matroskaTrack 2 "A_OPUS" []
      info = ebmlElement 0x1549A966 $ ebmlUint 0x2AD7B1 1000000 <> ebmlElement 0x4489 (be 8 $ fromIntegral $ castDoubleToWord64 2000)
      cluster = ebmlElement 0x1F43B675 $ ebmlUint 0xE7 0 <> ebmlElement 0xA3 (B.replicate 100 0)
      shown = [videoOf "V_VP9" 320 240 Rotation0, audioOf "A_OPUS"]
      expected = Right (Media Matroska (Just 2000) shown)
      videoTrack codec = matroskaHeader "webm" <> unknownSegment (ebmlElement 0x1654AE6B (matroskaTrack 1 codec [(0xB0, 1440), (0xBA, 1080)]))
  readMediaBytes (matroskaHeader "webm" <> ebmlElement 0x18538067 (ebmlElement 0x114D9B74 (B.replicate 40 0) <> info <> entries <> cluster)) >>= (@?= expected)
  readMediaBytes (matroskaHeader "matroska" <> unknownSegment (ebmlElement 0xEC (B.replicate 10 0) <> entries <> info <> cluster)) >>= (@?= expected)
  readMediaBytes (matroskaHeader "webm" <> unknownSegment (entries <> unknownCluster)) >>= (@?= Right (Media Matroska Nothing shown))
  readMediaBytes (matroskaHeader "webm" <> unknownSegment (ebmlElement 0x1549A966 (ebmlUint 0x2AD7B1 1000 <> ebmlElement 0x4489 (be 4 $ fromIntegral $ castFloatToWord32 1500000)) <> entries))
    >>= (@?= Right (Media Matroska (Just 1500) shown))
  readMediaBytes (videoTrack "V_AV1") >>= (@?= Right (Media Matroska Nothing [videoOf "V_AV1" 1440 1080 Rotation0]))
  readMediaBytes (matroskaHeader "webm" <> unknownSegment (ebmlElement 0x1654AE6B (matroskaTrack 1 "V_MPEG4/ISO/AVC" [(0xB0, 1440), (0xBA, 1080), (0x54B0, 1920), (0x54BA, 1080)]) <> info))
    >>= (@?= Right (Media Matroska (Just 2000) [videoOf "V_MPEG4/ISO/AVC" 1920 1080 Rotation0]))
  forM_ [(3, (16, 9), 1920), (1, (32, 18), 1920), (2, (4, 3), 1440), (4, (16, 9), 1440)] \(unit, (w, h), shownWidth) ->
    readMediaBytes (matroskaHeader "webm" <> unknownSegment (ebmlElement 0x1654AE6B (matroskaTrack 1 "V_VP8" [(0xB0, 1440), (0xBA, 1080), (0x54B0, w), (0x54BA, h), (0x54B2, unit)])))
      >>= (@?= Right (Media Matroska Nothing [videoOf "V_VP8" shownWidth 1080 Rotation0]))
  forM_ [((0, 0, 90), Rotation90), ((0, 0, -90), Rotation270), ((0, 0, 180), Rotation180), ((0, 0, -180), Rotation180), ((0, 0, 45), Rotation0), ((90, 0, 90), Rotation0), ((0, 10, 90), Rotation0)] \(pose, rotation') ->
    readMediaBytes (matroskaHeader "webm" <> unknownSegment (ebmlElement 0x1654AE6B (projectedTrack 0 pose)))
      >>= (@?= Right (Media Matroska Nothing [videoOf "V_VP9" 320 240 rotation']))
  readMediaBytes (matroskaHeader "webm" <> unknownSegment (ebmlElement 0x1654AE6B (projectedTrack 1 (0, 0, 90)))) >>= (@?= Right (Media Matroska Nothing [videoOf "V_VP9" 320 240 Rotation0]))
  where
    unknownCluster = ebmlId 0x1F43B675 <> "\x01\xFF\xFF\xFF\xFF\xFF\xFF\xFF" <> ebmlUint 0xE7 0

unit_mediaRefusals :: IO ()
unit_mediaRefusals = do
  png <- largePng
  readMediaBytes png >>= (@?= refused "unsupported media format")
  readMediaBytes "\0\0\0\8fty" >>= (@?= refused "unsupported media format")
  readMediaBytes (ftyp <> mdat 100) >>= (@?= refused "no MP4 header")
  readMediaBytes (ftyp <> B.take 200 (moov 1000 1000 [videoTrak rotation0 (64, 48) "avc1"])) >>= (@?= refused "invalid MP4 box")
  readMediaBytes (ftyp <> moov 1000 1000 [trak "vide" (tkhd rotation0 (0, 0)) 1000 (visualEntry "avc1" (0, 0))]) >>= (@?= refused "no video size")
  readMediaBytes (ftyp <> moov 1000 1000 [trakStsd "soun" (tkhd rotation0 (0, 0)) 1000 $ stsdBox 2 [mp4a 0 0x40 aacLC]]) >>= (@?= refused "invalid MP4 sample description")
  readMediaBytes (ftyp <> moov 1000 1000 (replicate 33 $ audioTrak $ box "Opus" $ B.replicate 28 0)) >>= (@?= refused "too many tracks")
  readMediaBytes (ftyp <> box "moov" (B.replicate (33 * 1048576) 0)) >>= (@?= refused "MP4 header is too large")
  readMediaWith defaultLimits {memoryLimitMB = 16} (ftyp <> box "moov" (box "free" $ B.replicate (20 * 1048576) 0)) >>= (@?= refused "image is too large")
  readMediaBytes (matroskaHeader "mkv3d" <> unknownSegment "") >>= (@?= refused "unsupported media format")
  readMediaBytes (matroskaHeader "webm" <> unknownSegment (ebmlElement 0x1654AE6B (matroskaTrack 1 "V_VP8" [(0xB0, 1440), (0xBA, 1080)] <> ebmlElement 0xAE (ebmlUint 0x83 1 <> ebmlElement 0xE0 (ebmlUint 0xB0 1440 <> ebmlUint 0xBA 1080 <> ebmlElement 0x54B0 (be 8 $ 2 ^ (32 :: Int)) <> ebmlUint 0x54BA 9)))))
    >>= (@?= refused "invalid Matroska video size")
  readMediaBytes (matroskaHeader "webm" <> unknownSegment (ebmlElement 0x1654AE6B (ebmlElement 0xAE (ebmlUint 0x83 1 <> ebmlElement 0xE0 (ebmlUint 0xB0 320 <> ebmlUint 0xBA 240 <> ebmlElement 0x7670 (ebmlElement 0x7675 "\0\0"))))))
    >>= (@?= refused "invalid Matroska projection")
  readMediaBytes (matroskaHeader "webm" <> ebmlElement 0x18538067 (B.replicate 20 0)) >>= (@?= refused "invalid Matroska element")
  readMediaBytes (matroskaHeader "webm" <> ebmlElement 0x18538067 (B.replicate 20 0xEC)) >>= (@?= refused "truncated Matroska element")
  shrunk <- readMedia defaultLimits {memoryLimitMB = 64} 100000 \offset n -> pure $ B.take n $ B.drop (fromIntegral offset) $ ftyp <> B.take 100 (moov 1000 1000 [videoTrak rotation0 (64, 48) "avc1"])
  shrunk @?= refused "invalid MP4 box"
  where
    refused :: String -> Either MediaError Media
    refused = Left . MediaRefused

unit_mediaUnfinished :: IO ()
unit_mediaUnfinished = do
  let manyEntries = matroskaHeader "webm" <> unknownSegment (ebmlElement 0x1654AE6B $ B.concat $ replicate 2000000 "\xAE\x80")
  readMediaWith defaultLimits {memoryLimitMB = 64, timeoutMs = 1} manyEntries >>= (@?= Left (MediaUnfinished "deadline exceeded"))
  readMediaWith defaultLimits {memoryLimitMB = 64} manyEntries >>= (@?= Right (Media Matroska Nothing []))

unit_mediaInvalidLimits :: IO ()
unit_mediaInvalidLimits = readMediaWith defaultLimits {memoryLimitMB = 0} (ftyp <> moov 1000 1000 [videoTrak rotation0 (64, 48) "avc1"]) >>= (@?= Left (MediaUnfinished "invalid argument"))

unit_moduleExports :: IO ()
unit_moduleExports = do
  header <- BC.readFile "cbits/image-wasm.h"
  [BC.takeWhile (/= '\'') name | line <- BC.lines header, Just name <- [B.stripPrefix "/* export: '" line]]
    @?= ["_initialize", "media", "buffer", "feed", "probe", "decode", "start", "prepare", "next", "error", "load", "spin", "tree", "grow", "fuel", "depth"]

unit_mediaModuleOutputChecks :: IO ()
unit_mediaModuleOutputChecks = do
  step 1000 [request 900 100] >>= (@?= Right (Left (900, 100)))
  step (2 ^ (40 :: Int) + 65536) [request (2 ^ (40 :: Int)) 65536] >>= (@?= Right (Left (2 ^ (40 :: Int), 65536)))
  step gib [request 0 maxRequest] >>= (@?= Right (Left (0, maxRequest)))
  step gib [request 0 (maxRequest + 1)] >>= (@?= Left "invalid sandbox output")
  step 1000 [request 100 100, request 200 100] >>= (@?= Right (Left (200, 100)))
  step 1000 [done 1 1 2500 [track 1 (320, 240, 90) "avc1", track 2 (0, 0, 0) "mp4a.40.2", track 3 (0, 0, 0) "tx3g"]]
    >>= (@?= Right (Right $ Media MP4 (Just 2500) [videoOf "avc1" 320 240 Rotation90, audioOf "mp4a.40.2", textOf "tx3g"]))
  step 1000 [done 2 0 0 []] >>= (@?= Right (Right $ Media Matroska Nothing []))
  step 1000 [done 2 0 0 (replicate 32 $ track 2 (0, 0, 0) "A_OPUS")] >>= (@?= Right (Right $ Media Matroska Nothing (replicate 32 $ audioOf "A_OPUS")))
  step 1000 [words32 [at + recordSize, 0, 0, 0] <> B.replicate (recordSize - 16) 0 <> "invalid MP4 box\0"] >>= (@?= Left "invalid MP4 box")
  forM_
    [ [request 900 101]
    , [request 1000 1]
    , [request (2 ^ (32 :: Int)) 1]
    , [request 100 100, request 199 100]
    , [done 0 0 0 [audio]]
    , [done 3 0 0 [audio]]
    , [done 1 2 0 [audio]]
    , [done 1 1 0 [audio]]
    , [done 1 0 10 [audio]]
    , [done 1 1 (2 ^ (40 :: Int) + 1) [audio]]
    , [words32 [0, 0, 0, 0, 1, 0, 0, 0, 33]]
    , [done 1 0 0 [track 0 (0, 0, 0) "avc1"]]
    , [done 1 0 0 [track 4 (0, 0, 0) "avc1"]]
    , [done 1 0 0 [track 1 (0, 48, 0) "avc1"]]
    , [done 1 0 0 [track 1 (64, 65536, 0) "avc1"]]
    , [done 1 0 0 [track 1 (64, 48, 45) "avc1"]]
    , [done 1 0 0 [track 1 (64, 48, 360) "avc1"]]
    , [done 1 0 0 [track 2 (64, 48, 0) "A_OPUS"]]
    , [done 1 0 0 [track 3 (0, 0, 90) "tx3g"]]
    , [done 1 0 0 [track 1 (64, 48, 0) ""]]
    , [done 1 0 0 [words32 [2, 0, 0, 0] <> "A\tOPUS" <> B.replicate 26 0]]
    , [done 1 0 0 [words32 [2, 0, 0, 0] <> B.replicate 32 0x41]]
    , [done 1 0 0 [audio, track 2 (0, 0, 0) ""]]
    , [words32 [maxBound, 0, 0, 0]]
    , [words32 [at + recordSize, 0, 0, 0] <> B.replicate (recordSize - 16) 0 <> "\0"]
    ]
    \records -> step 1000 records >>= (@?= Left "invalid sandbox output")
  readSandboxMedia limits 1000 maxBound [words32 [0, 1, 0, 0]] >>= (@?= Left "invalid sandbox output")
  where
    limits = defaultLimits {memoryLimitMB = 16}
    at = 65536
    gib = 2 ^ (30 :: Int)
    maxRequest = 32 * 1048576 + 65536
    recordSize = 36 + 32 * 48
    step size = readSandboxMedia limits (fromIntegral size) (fromIntegral at)
    request :: Int -> Int -> ByteString
    request offset n = words32 [0, n, offset .&. 0xFFFFFFFF, offset `shiftR` 32]
    done :: Int -> Int -> Int -> [ByteString] -> ByteString
    done container hasDuration duration entries = words32 [0, 0, 0, 0, container, hasDuration, duration .&. 0xFFFFFFFF, duration `shiftR` 32, length entries] <> B.concat entries
    track :: Int -> (Int, Int, Int) -> ByteString -> ByteString
    track kind (w, h, r) name = words32 [kind, w, h, r] <> name <> B.replicate (32 - B.length name) 0
    audio = track 2 (0, 0, 0) "A_OPUS"
    words32 :: [Int] -> ByteString
    words32 = foldMap (le 4)

unit_mediaFeedRefusals :: IO ()
unit_mediaFeedRefusals = do
  let file = ftyp <> moov 1000 1000 [videoTrak rotation0 (64, 48) "avc1"]
      feed = feedSandboxMedia defaultLimits {memoryLimitMB = 64} (fromIntegral $ B.length file)
      requested = Right (Left (0, B.length file))
      result = Right (Right $ Media MP4 (Just 1000) [videoOf "avc1" 64 48 Rotation0])
  feed [file] >>= (@?= [requested, result])
  feed [file, "x"] >>= (@?= [requested, result, Left "invalid argument"])
  feed [file <> "x"] >>= (@?= [requested, Left "invalid argument"])
  feed [file <> "x", file] >>= (@?= [requested, Left "invalid argument", Left "invalid argument"])

unit_neverEnding :: IO ()
unit_neverEnding = do
  (budget, t1) <- timed $ spinSandbox defaultLimits {timeoutMs = 0} 100000000
  budget @?= Left "budget exceeded"
  assertBool ("budget stop after " <> show t1) $ t1 < 10
  (deadline, t2) <- timed $ spinSandbox defaultLimits {timeoutMs = 100} maxBound
  deadline @?= Left "deadline exceeded"
  assertBool ("deadline stop after " <> show t2) $ t2 >= 0.1 && t2 < 1
  (recursion, t3) <- timed $ treeSandbox defaultLimits {timeoutMs = 0} 1000000 30
  recursion @?= Left "budget exceeded"
  assertBool ("recursion stop after " <> show t3) $ t3 < 1
  (recursionDeadline, t4) <- timed $ treeSandbox defaultLimits {timeoutMs = 100} maxBound 30
  recursionDeadline @?= Left "deadline exceeded"
  assertBool ("recursion deadline stop after " <> show t4) $ t4 >= 0.1 && t4 < 1

unit_growthDeadline :: IO ()
unit_growthDeadline = do
  growSandbox defaultLimits {memoryLimitMB = 16, timeoutMs = 0} 0 >>= assertBool "memory grown to 16 MiB without a deadline" . isRight
  growSandbox defaultLimits {memoryLimitMB = 16, timeoutMs = 20, checkInterval = 2 ^ (30 :: Int)} (2 ^ (29 :: Int)) >>= (@?= Left "deadline exceeded")

unit_concurrent :: IO ()
unit_concurrent = do
  inputs <- mapM B.readFile . take 8 =<< testFiles pngDir ".png"
  expected <- forM inputs \input -> fmap (samples . fst) <$> sandboxedWith defaultLimits Right input
  results <- replicateM 8 do
    done <- newEmptyMVar
    _ <- forkIO $ putMVar done =<< forM [1 :: Int .. 40] \i ->
      if even i
        then (== Left "sandbox trap 1") <$> loadSandboxByte defaultLimits {memoryLimitMB = 16} maxBound
        else (== expected) <$> forM inputs \input -> fmap (samples . fst) <$> sandboxedWith defaultLimits Right input
    pure done
  forM_ results \done -> takeMVar done >>= assertBool "every trap and decode as expected" . and

unit_stillFrames :: IO ()
unit_stillFrames = do
  jpeg <- B.readFile $ jpegDir </> "testorig.jpg"
  pngs <- mapM (B.readFile . (pngDir </>)) ["basn6a08.png", "basn2c08.png", "basn0g08.png", "tbrn2c08.png", "basn2c16.png", "basn0g02.png", "basn0g16.png", "basn3p02.png", "basn3p08.png", "basi0g04.png", "basi2c08.png"]
  webps <- mapM webpTestFile ["test.webp", "lossy_alpha1.webp", "lossless1.webp"]
  randomAlpha <- webpTestFile "lossless_big_random_alpha.webp"
  decodeImage (options defaultLimits Right) randomAlpha >>= assertBool "lossless_big_random_alpha.webp: translucent pixels" . either (const False) (\(_, image, _) -> translucent image)
  animatedWebp <- head <$> webpAnimations
  let cmyk = BL.toStrict $ encodeDirectJpegAtQualityWithMetadata 90 mempty (generateImage (\x y -> PixelCMYK8 (fromIntegral $ x * 7) (fromIntegral $ y * 11) 40 (fromIntegral $ x + y)) 37 23)
      grey = BL.toStrict $ encodeDirectJpegAtQualityWithMetadata 90 mempty (generateImage (\x y -> fromIntegral (x * 5 + y * 3) :: Pixel8) 37 23)
      undeclaredAlpha = flipBit 24 4 randomAlpha
      jpegSizes = [id, \(w, h) -> ((w + 1) `div` 2, (h + 1) `div` 2)]
      inputs = [(jpeg, jpegSizes), (cmyk, jpegSizes), (grey, jpegSizes), (undeclaredAlpha, take 2 frameScales)] <> map (,frameScales) (pngs <> webps <> [animatedWebp] <> generatedGifs <> map snd (juicyBitmaps <> craftedBitmaps <> juicyTiffs) <> [tiff | (_, _, tiff, _) <- craftedTiffs])
  forM_ inputs \(input, scales) -> forM_ scales \scale -> do
    let decodeOptions = options defaultLimits (Right . scale)
    (header, image, metadata) <- either assertFailure pure =<< decodeImage decodeOptions input
    frames <- either assertFailure pure =<< openFrames decodeOptions (const Still) input
    let size = scale $ headerSize header
        name = show header <> " at " <> show size
    assertEqual (name <> ": header") header (framesHeader frames)
    assertEqual (name <> ": metadata") metadata (framesMetadata frames)
    assertEqual (name <> ": alpha") (hasAlpha image) (framesAlpha frames)
    rgba <- readFrame frames PremultipliedRGBA size
    bgra <- readFrame frames PremultipliedBGRA size
    closeFrames frames
    assertEqual (name <> ": RGBA") (Right (premultipliedImage image, 0)) rgba
    assertEqual (name <> ": BGRA") (Right (swapRedBlue $ premultipliedImage image, 0)) bgra
  where
    hasAlpha = \case
      ImageRGBA8 _ -> True
      _ -> False
    translucent = V.any (/= 255) . V.ifilter (\i _ -> i `mod` 4 == 3) . imageData . JP.convertRGBA8

unit_gifStillFrames :: IO ()
unit_gifStillFrames = do
  dir <- getEnv "GIF_TEST_SUITE"
  suite <- mapM B.readFile =<< testFiles dir ".gif"
  forM_ (zip [1 :: Int ..] $ suite <> generatedGifs) \(n, gif) -> forM_ frameScales \scale -> do
    still <- openFrames (options defaultLimits (Right . scale)) (const Still) gif >>= traverse \frames ->
      readFrame frames PremultipliedRGBA (framesSize frames) <* closeFrames frames
    animated <- sandboxFrameResults scale gif
    assertEqual ("GIF " <> show n <> ": the still and the first frame of the animation") (fst <$> (animated >>= head . snd)) (fst <$> join still)

unit_fullSizeStillFrames :: IO ()
unit_fullSizeStillFrames = do
  let size = (4320, 4320)
      rgb = photo size
      gif = gifOf size LoopingNever [gifFrame (0, 0) size Nothing DisposalAny gifNoise]
  jpeg <- baselineJpeg 0 rgb
  outcomes <- forM [("JPEG", jpeg), ("PNG", BL.toStrict $ JP.encodePng rgb), ("GIF", gif)] \(name, input) -> do
    (_, image, _) <- either assertFailure pure =<< decodeImage (options defaultLimits Right) input
    opened <- openFrames (options defaultLimits {memoryLimitMB = 128} Right) (const Still) input
    frame <- either (pure . Left) (\frames -> readFrame frames PremultipliedRGBA size <* closeFrames frames) opened
    pure (name <> " of " <> show (B.length input) <> " bytes", (== (premultipliedImage image, 0)) <$> frame)
  assertEqual "frames within 128 MiB, equal to the decoded images" [(name, Right True) | (name, _) <- outcomes] outcomes

unit_frameRows :: IO ()
unit_frameRows = do
  png <- B.readFile $ pngDir </> "basn6a08.png"
  let (w, h) = (32, 32)
      stride = w * 4 + 12
      still = openFrames (options defaultLimits Right) (const Still) png >>= either assertFailure pure
  frames <- still
  expected <- readFrame frames PremultipliedRGBA (w, h) >>= either assertFailure (pure . fst)
  buffer <- VM.replicate (stride * h) 0xA5
  VM.unsafeWith buffer (\p -> nextFrame frames PremultipliedRGBA p stride) >>= (@?= Right 0)
  rows <- V.freeze buffer
  forM_ [0 .. h - 1] \y -> do
    V.slice (y * stride) (w * 4) rows @?= V.slice (y * w * 4) (w * 4) expected
    V.slice (y * stride + w * 4) 12 rows @?= V.replicate 12 0xA5
  closeFrames frames
  void <$> readFrame frames PremultipliedRGBA (w, h) >>= (@?= Left "image is closed")
  stopped <- still
  VM.unsafeWith buffer (\p -> nextFrame stopped PremultipliedRGBA p (w * 4 - 1)) >>= (@?= Left "invalid argument")
  void <$> readFrame stopped PremultipliedRGBA (w, h) >>= (@?= Left "invalid argument")
  jpeg <- B.readFile $ jpegDir </> "testorig.jpg"
  void <$> openFrames (options defaultLimits Right) (const Animation) jpeg >>= (@?= Left "invalid decode options")

unit_framesPlaybackAndSize :: IO ()
unit_framesPlaybackAndSize = do
  jpeg <- B.readFile $ jpegDir </> "testorig.jpg"
  png <- B.readFile $ pngDir </> "basn6a08.png"
  let gif = head generatedGifs
  forM_ [(jpeg, Still, (114, 75), 0), (png, Still, (16, 16), 0), (gif, Still, (32, 24), 0), (gif, Animation, (32, 24), 40)] \(input, playback, size, duration) -> do
    frames <- either assertFailure pure =<< openFrames (options defaultLimits (\(w, h) -> Right ((w + 1) `div` 2, (h + 1) `div` 2))) (const playback) input
    (framesPlayback frames, framesSize frames) @?= (playback, size)
    fmap snd <$> readFrame frames PremultipliedRGBA (framesSize frames) >>= (@?= Right duration)
    closeFrames frames

unit_webpAnimationFrames :: IO ()
unit_webpAnimationFrames = do
  animations <- webpAnimations
  length animations @?= 24
  forM_ (zip [1 :: Int ..] animations) \(n, webp) -> do
    let name = "animation " <> show n
    (ImageHeader {format, width, loopCount}, full) <- sandboxFrames id webp >>= either (assertFailure . ((name <> ": ") <>)) pure
    (format, loopCount, map snd full) @?= (WebP, animationLoops, animationDurations)
    half <- sandboxFrames halve webp >>= either (assertFailure . ((name <> " at half size: ") <>)) (pure . snd)
    forM_ (zip3 [1 :: Int ..] full half) \(k, (canvas, duration), (scaled, duration')) -> do
      duration' @?= duration
      let largest = V.maximum $ halfDifferences width canvas scaled
      assertBool (name <> ", frame " <> show k <> " at half size: samples differ from the averages of the full frame by up to " <> show largest) $ largest <= 2

unit_gifConformance :: IO ()
unit_gifConformance = do
  dir <- getEnv "GIF_TEST_SUITE"
  names <- filter (not . null) . lines <$> readFile (dir </> "TESTS")
  assertBool "GIF test suite" $ length names >= 80
  problems <- forM names \name -> do
    conf <- parseConf <$> readFile (dir </> name <> ".conf")
    gif <- B.readFile $ dir </> setting conf "config" "input"
    expected <- forM (expectedFrames conf) \frame -> (,10 * maybe 0 read (lookupSetting conf frame "delay")) <$> expectedPixels dir conf frame
    sandbox <- sandboxFrames id gif
    pure (name, conformance conf (lookup name gifSeparateImages) expected sandbox)
  let failing = [(name, issue) | (name, Just issue) <- problems]
  assertEqual ("GIF conformance: " <> show failing) gifDeviations (map fst failing)
  where
    conformance conf separate expected = \case
      Left e
        | null expected -> Nothing
        | otherwise -> Just $ "refused: " <> e
      Right (ImageHeader {width, height, frameCount, loopCount}, frames)
        | null expected -> Just $ "decoded " <> show frameCount <> " frames, expected none"
        | (width, height) /= (read $ setting conf "config" "width", read $ setting conf "config" "height") -> Just $ "size " <> show (width, height)
        | loopCount /= expectedLoops (length expected) (setting conf "config" "loop-count") -> Just $ "loop count " <> show loopCount
        | Just (images, shown) <- separate, length frames /= images || map (frames !!) shown /= expected -> Just $ "frames of the separate images differ"
        | Nothing <- separate, frames /= expected -> Just $ "frames differ: " <> show [k | (k, a, b) <- zip3 [0 :: Int ..] frames expected, a /= b] <> " of " <> show (length frames, length expected)
        | otherwise -> Nothing
    expectedLoops frames loops
      | frames <= 1 = 1
      | loops == "infinite" = 0
      | otherwise = read loops + 1

unit_frameLimits :: IO ()
unit_frameLimits = do
  let dots = gifOf (1024, 1024) LoopingForever $ replicate 100 (gifFrame (0, 0) (1, 1) Nothing DisposalAny \_ _ -> 7) <> [gifFrame (0, 0) (1024, 1024) Nothing DisposalAny gifNoise]
  budgeted <- either assertFailure pure =<< openFramesWithBudget unlimitedBudget {base = 500000} (options defaultLimits {timeoutMs = 0} Right) (const Animation) dots
  small <- replicateM 100 $ readFrame budgeted PremultipliedRGBA (1024, 1024)
  assertBool "each 1x1 frame decoded within its own budget" $ all isRight small
  replicateM 2 (void <$> readFrame budgeted PremultipliedRGBA (1024, 1024)) >>= (@?= replicate 2 (Left "budget exceeded"))
  wide <- evaluate $ gifWiderThanCanvas 1000000
  deadlined <- either assertFailure pure =<< openFramesWithBudget unlimitedBudget (options defaultLimits {timeoutMs = 100} Right) (const Animation) wide
  threadDelay 200000
  (firstFrame, t1) <- timedFrame deadlined (16, 16)
  assertBool ("the 1x1 frame decoded within its own deadline after the session's, " <> show t1 <> " s") $ isRight firstFrame
  (secondFrame, t2) <- timedFrame deadlined (16, 16)
  secondFrame @?= Left "deadline exceeded"
  assertBool ("deadline stop after " <> show t2) $ t2 >= 0.1 && t2 < 1
  animated <- evaluate $ gifOf (64, 48) LoopingForever [gifFrame (0, 0) (64, 48) Nothing DisposalAny \x y -> fromIntegral (x + y + k) | k <- [0 .. 9]]
  long <- either assertFailure pure =<< openFrames (options defaultLimits {timeoutMs = 50} Right) (const Animation) animated
  read' <- replicateM 10 (readFrame long PremultipliedRGBA (64, 48) <* threadDelay 20000)
  assertBool "every frame decoded" $ all isRight read'
  where
    timedFrame frames size = timed $ void <$> readFrame frames PremultipliedRGBA size

unit_lastFrameInPlaceOfDamagedFrames :: IO ()
unit_lastFrameInPlaceOfDamagedFrames = do
  first <- webpTestFile "lossless_vec_1_1.webp"
  second <- webpTestFile "lossless_vec_1_5.webp"
  let frame duration payload = ((0, 0), (16, 16), 0, duration, payload)
      frames = [frame 100 $ B.drop 12 first, frame 200 $ B.drop 12 second]
      broken = frame 300 $ chunk "VP8L" $ B.take 6 $ B.drop 20 first
      gif = generatedGifs !! 1
  forM_ [(webpAnimation 0 (16, 16) frames, webpAnimation 0 (16, 16) (frames <> [broken])), (gif, B.take (B.length gif - 100) gif)] \(whole, damaged) -> do
    (_, played) <- either assertFailure pure =<< sandboxFrames id whole
    opened <- either assertFailure pure =<< openFrames (options defaultLimits Right) (const Animation) damaged
    shown <- replicateM 6 $ readFrame opened PremultipliedRGBA (framesSize opened)
    closeFrames opened
    let loop = take 2 played <> [(fst $ played !! 1, 0)]
    (frameCount $ framesHeader opened, shown) @?= (3, map Right $ loop <> loop)

unit_frameSessions :: IO ()
unit_frameSessions = do
  animated <- (: generatedGifs) . head <$> webpAnimations
  expected <- mapM (sandboxFrames id) animated
  frames <- forM animated \input -> either assertFailure pure =<< openFrames (options defaultLimits Right) (const Animation) input
  interleaved <- forM [0 .. 2 * maximum (map (frameCount . framesHeader) frames) - 1] \_ -> forM frames \f -> readFrame f PremultipliedRGBA (framesSize f)
  forM_ (zip3 [1 :: Int ..] expected (transpose interleaved)) \(n, decoded, frames') ->
    case decoded of
      Right (_, single) -> assertEqual ("animation " <> show n <> " read with the others, twice") (map Right $ take (length frames') $ cycle single) frames'
      Left e -> assertFailure e
  forM_ frames \f -> do
    rewindFrames f
    firstFrame <- readFrame f PremultipliedRGBA (framesSize f)
    _ <- readFrame f PremultipliedRGBA (framesSize f)
    rewindFrames f
    again <- readFrame f PremultipliedRGBA (framesSize f)
    again @?= firstFrame
    closeFrames f
  results <- replicateM 8 do
    done <- newEmptyMVar
    _ <- forkIO $ putMVar done . (== expected) =<< mapM (sandboxFrames id) animated
    pure done
  forM_ results \done -> takeMVar done >>= assertBool "every animation read on 8 threads as alone"

unit_prepareSameAsReference :: IO ()
unit_prepareSameAsReference = do
  photoJpeg <- encodeRGB 90 Nothing $ photo (1600, 1200)
  baseline <- baselineJpeg 0 $ photo (800, 600)
  adobeJpeg <- insertJpegSegments [(0xE2, "ICC_PROFILE\0\1\1" <> adobeRgb)] <$> encodeRGB 90 Nothing (photo (640, 480))
  let cmykInks = generateImage (\x y -> PixelCMYK8 (fromIntegral $ x `div` 3) (fromIntegral $ y `div` 2) (fromIntegral $ x + y) 40) 300 200
  cmyk <- V.unsafeWith (imageData cmykInks) \pixels -> cJpeg $ cmykJpeg pixels 300 200 0
  webp <- webpTestFile "test.webp"
  (_, _, Metadata {iccProfile = converted}) <- either assertFailure pure =<< decodeImage (options defaultLimits Right) adobeJpeg
  displayP3 <- maybe (assertFailure "no Display P3 profile") pure converted
  sampled <- forM samplings \(sampling, layout) -> forM [False, True] \progressive ->
    (sampling <> if progressive then " progressive JPEG in successive approximation" else " baseline JPEG",) <$> sampledJpeg layout progressive (photo (801, 599))
  oriented <- sampledJpeg (3, 2, 2) True $ photo (641, 479)
  halvedOnce <- baselineJpeg 0 $ photo (4321, 3001)
  quarter <- baselineJpeg 0 $ photo (9001, 603)
  eighth <- baselineJpeg 0 $ photo (17300, 200)
  halvedFourTimes <- baselineJpeg 0 $ photo (40000, 100)
  p3Jpeg <- insertJpegSegments [(0xE2, "ICC_PROFILE\0\1\1" <> displayP3)] <$> baselineJpeg 0 (photo (640, 480))
  screenshot <- either assertFailure pure =<< Spng.encodePng (Spng.EncodeOptions 1 False Nothing) (screen (5120, 2880))
  wideAlpha <- either assertFailure pure =<< Spng.encodePng (Spng.EncodeOptions 1 False Nothing) (gradient (4400, 1200))
  let grey = BL.toStrict $ encodeDirectJpegAtQualityWithMetadata 90 mempty (generateImage (\x y -> fromIntegral (x * 5 + y * 3) :: Pixel8) 300 200)
      opaquePng = BL.toStrict $ JP.encodePng $ photo (900, 700)
      alphaPng = BL.toStrict $ JP.encodePng $ gradient (500, 300)
      noisyAlphaPng = BL.toStrict $ JP.encodePng $ generateImage (\x y -> let n = noise x y in PixelRGBA8 (fromIntegral n) (fromIntegral $ n `shiftR` 8) (fromIntegral $ n `shiftR` 16) (fromIntegral $ n `shiftR` 24)) 600 400
      orientedTiff = tiffFile LittleEndian strips (basicTags (641, 479) [8, 8, 8] 2 <> [(274, 3, [6])]) [B.pack $ V.toList $ imageData $ photo (641, 479)]
      bytes format maxSize = (PrepareFile format maxSize, (OutputBytes $ case format of PreparePNG -> Just PNG; PrepareJPEG -> Just JPEG; PrepareAuto -> Nothing, maxSize))
      dataUri maxSize = (PrepareDataUri maxSize, (OutputDataUri, maxSize))
      halved = HalvedWithin 4320
      picked = [(halved, False, [bytes PrepareAuto 261120, dataUri 14000])]
      shared = [(FittedWithin 2000, False, [bytes PrepareAuto 261120, dataUri 14000])]
      profilePicture = [(halved, True, [dataUri 12500])]
      forced = [(halved, False, [bytes PrepareJPEG 261120]), (halved, False, [bytes PreparePNG 261120])]
      wallpaper = [(halved, False, [bytes PrepareAuto 5000000])]
      p3Length = B.length displayP3
      p3UriLength = 4 * ((p3Length + 2) `div` 3)
      p3Boundary = [(halved, False, [bytes PrepareAuto (10 * p3Length), dataUri (10 * p3UriLength)]), (halved, False, [bytes PrepareAuto (10 * p3Length - 1), dataUri (10 * p3UriLength - 1)])]
      cases =
        [(name, jpeg, picked <> shared) | (name, jpeg) <- concat sampled]
          <> [(name, jpeg, profilePicture) | (name, jpeg) <- take 2 $ concat sampled]
          <> [("JPEG of orientation " <> show o, insertJpegSegments [(0xE1, "Exif\0\0" <> orientationExif o)] oriented, picked) | o <- [1 .. 8]]
          <> [("JPEG of little-endian orientation " <> show o, insertJpegSegments [(0xE1, "Exif\0\0" <> littleEndianExif o)] oriented, picked) | o <- [1 .. 8]]
          <> [ ("JPEG of orientation 6", insertJpegSegments [(0xE1, "Exif\0\0" <> orientationExif 6)] oriented, profilePicture <> shared)
             , ("JPEG of 4321x3001, at the DCT scale 1/2 of 2161x1501 resized to 2160x1500", halvedOnce, picked <> shared <> wallpaper)
             , ("JPEG of 9001x603, at the DCT scale 1/4 of 2251x151 resized to 2250x151", quarter, picked <> shared)
             , ("JPEG of 17300x200, at the DCT scale 1/8 of 2163x25 resized to 2162x25", eighth, picked <> shared)
             , ("JPEG of 40000x100, halved 4 times, at the DCT scale 1/8", halvedFourTimes, picked <> shared)
             , ("JPEG with the Display P3 profile, at the limits of its profile", p3Jpeg, p3Boundary)
             , ("progressive JPEG", photoJpeg, picked <> shared <> profilePicture)
             , ("baseline JPEG", baseline, picked <> forced)
             , ("JPEG with an Adobe RGB profile", adobeJpeg, picked)
             , ("grey JPEG", grey, picked <> forced)
             , ("Adobe CMYK JPEG", cmyk, picked)
             , ("opaque PNG", opaquePng, picked <> shared <> forced)
             , ("PNG with alpha", alphaPng, picked <> shared <> forced <> profilePicture)
             , ("grey PNG", BL.toStrict $ JP.encodePng $ generateImage (\x y -> fromIntegral (x * 3 + y * 5) :: Pixel8) 301 203, picked)
             , ("grey PNG with alpha", BL.toStrict $ JP.encodePng $ greyAlpha (301, 203), picked <> forced)
             , ("PNG of a palette with transparency", palettePng (257, 129), picked <> forced)
             , ("16-bit PNG", BL.toStrict $ JP.encodePng $ generateImage (\x y -> PixelRGB16 (fromIntegral $ x * 211) (fromIntegral $ y * 307) (fromIntegral $ (x + y) * 101)) 300 200, picked)
             , ("16-bit PNG with alpha", BL.toStrict $ JP.encodePng $ generateImage (\x y -> PixelRGBA16 (fromIntegral $ x * 211) (fromIntegral $ y * 307) (fromIntegral $ (x + y) * 101) (fromIntegral $ (x * y) * 13)) 300 200, picked <> forced)
             , ("noisy PNG with alpha", noisyAlphaPng, profilePicture <> [(halved, False, [dataUri 60])])
             , ("TIFF of orientation 6", orientedTiff, picked <> shared)
             , ("opaque PNG screenshot of 5120x2880", screenshot, picked <> shared)
             , ("PNG of 4400x1200 with alpha", wideAlpha, picked <> shared <> profilePicture)
             , ("WebP", webp, picked <> shared)
             , ("GIF", head generatedGifs, picked <> shared)
             , ("GIF of 4x2", gifOf (4, 2) LoopingForever [gifFrame (0, 0) (4, 2) Nothing DisposalAny \_ _ -> 1], picked <> profilePicture)
             , ("PNG of 1x1", BL.toStrict $ JP.encodePng $ photo (1, 1), picked <> forced <> profilePicture)
             , ("JPEG of 2x2", BL.toStrict $ encodeDirectJpegAtQualityWithMetadata 90 mempty (generateImage (\x y -> fromIntegral (x * 100 + y * 50) :: Pixel8) 2 2), picked <> forced)
             , ("BMP", snd $ head juicyBitmaps, picked)
             , ("TIFF", snd $ head juicyTiffs, picked)
             ]
      limits = defaultLimits {timeoutMs = 120000}
      decodedInTheSandbox = ["JPEG with an Adobe RGB profile", "Adobe CMYK JPEG"]
  mismatches <- fmap concat $ forM cases \(name, input, requests) -> fmap concat $ forM requests \(box, square, outputs) -> do
    let label = name <> ", " <> show box <> (if square then ", square" else "") <> ", " <> show (map fst outputs)
        decoder = if name `elem` decodedInTheSandbox then SandboxDecoder else MasterJpegDecoder
    (prepared, preparedSeconds) <- timed $ prepareImage (PrepareOptions limits maxImagePixels box square (map fst outputs)) input
    (reference, referenceSeconds) <- timed $ referencePrepare decoder displayP3 limits maxImagePixels box square [(kind, fromIntegral maxSize) | (_, (kind, maxSize)) <- outputs] input
    putStrLn $ label <> ": " <> show preparedSeconds <> " s in the sandbox, " <> show referenceSeconds <> " s with the native reference"
    let expected = bimap (const ()) (map $ bimap (const ()) BL.toStrict) reference
        actual = bimap (const ()) (zipWith asOutput (map (fst . snd) outputs)) prepared
    pure [label <> ": " <> show (summary expected) <> " from the reference, " <> show (summary actual) <> " from the sandbox" | expected /= actual]
  assertEqual "prepared pictures that differ from the reference" [] mismatches
  where
    asOutput kind = bimap (const ()) \Prepared {preparedFormat, preparedBytes} -> case kind of
      OutputDataUri -> "data:image/" <> (if preparedFormat == PreparedPNG then "png" else "jpg") <> ";base64," <> B64.encode preparedBytes
      OutputBytes _ -> preparedBytes
    summary = fmap (map $ fmap \bytes -> (B.length bytes, md5Hex bytes))
    adobeRgb = rgbProfile (gammaCurve 0x23300) [(0x9C18, 0x4FA5, 0x04FC), (0x348D, 0xA02C, 0x0F95), (0x2631, 0x102F, 0xBE9C)]
    samplings = [("4:2:0", (3, 2, 2)), ("4:2:2", (3, 2, 1)), ("4:4:4", (3, 1, 1)), ("grey", (1, 1, 1))]
    orientationExif o = "MM\0*" <> be 4 8 <> be 2 1 <> be 2 0x0112 <> be 2 3 <> be 4 1 <> be 2 o <> be 2 0 <> be 4 0
    littleEndianExif o = "II*\0" <> le 4 8 <> le 2 1 <> le 2 0x0112 <> le 2 3 <> le 4 1 <> le 2 o <> le 2 0 <> le 4 0
    noise :: Int -> Int -> Int
    noise x y = let v = x * 73856093 `xor` y * 19349663 in v * 668265263 `xor` v `shiftR` 13

unit_readerSameAsBytes :: IO ()
unit_readerSameAsBytes = do
  progressive <- sampledJpeg (3, 2, 2) True $ photo (801, 599)
  webp <- webpTestFile "test.webp"
  animated <- head <$> webpAnimations
  let orientation6 = "MM\0*" <> be 4 8 <> be 2 1 <> be 2 0x0112 <> be 2 3 <> be 4 1 <> be 2 6 <> be 2 0 <> be 4 0
      oriented = insertJpegSegments [(0xE1, "Exif\0\0" <> orientation6)] progressive
      inputs =
        [ ("progressive JPEG with EXIF", oriented)
        , ("PNG", BL.toStrict $ JP.encodePng $ gradient (500, 300))
        , ("interlaced PNG", adam7Png 37 23 \x y -> [fromIntegral x, fromIntegral y, 9, fromIntegral (x * y)])
        , ("WebP", webp)
        , ("animated WebP", animated)
        , ("GIF", head generatedGifs)
        , ("BMP", snd $ head juicyBitmaps)
        ]
          <> [(name, tiff) | (name, tiff) <- take 4 juicyTiffs]
      half (w, h) = Right ((w + 1) `div` 2, (h + 1) `div` 2)
      prepare = PrepareOptions defaultLimits maxImagePixels (HalvedWithin 4320) False [PrepareFile PrepareAuto 261120, PrepareDataUri 14000]
  forM_ inputs \(name, input) -> do
    readCalls <- newIORef (0 :: Int)
    let reader = (bytesInput input) {inputRead = \offset p n -> modifyIORef' readCalls (+ 1) >> inputRead (bytesInput input) offset p n}
    forM_ [Right, half] \size -> do
      fromBytes <- fmap described <$> decodeImage (options defaultLimits size) input
      fromReader <- fmap described <$> decodeImageFrom (options defaultLimits size) reader
      assertEqual (name <> " decoded from a reader") fromBytes fromReader
    framesFromBytes <- firstFrame =<< openFrames (options defaultLimits Right) (const Animation) input
    framesFromReader <- firstFrame =<< openFramesFrom (options defaultLimits Right) (const Animation) reader
    assertEqual (name <> " first frame from a reader") framesFromBytes framesFromReader
    preparedFromBytes <- prepareImage prepare input
    preparedFromReader <- prepareImageFrom prepare reader
    assertEqual (name <> " prepared from a reader") preparedFromBytes preparedFromReader
    readCount <- readIORef readCalls
    assertBool (name <> " read") $ readCount > 0
  where
    described (header, img, metadata) = (header, samples img, metadata)
    firstFrame = either (pure . Left) \frames -> do
      let (w, h) = framesSize frames
      frame <- readFrame frames PremultipliedRGBA (w, h)
      closeFrames frames
      pure $ (framesHeader frames, framesMetadata frames,) <$> frame

unit_readerFailures :: IO ()
unit_readerFailures = do
  jpeg <- sampledJpeg (3, 2, 2) True $ photo (801, 599)
  webp <- webpTestFile "test.webp"
  let inputs = [("progressive JPEG", jpeg), ("PNG", BL.toStrict $ JP.encodePng $ gradient (500, 300)), ("WebP", webp), ("TIFF", snd $ head juicyTiffs)]
  forM_ inputs \(name, input) -> forM_ [0, B.length input `div` 3, B.length input - 1] \cut -> do
    let reader = (bytesInput input) {inputRead = \offset p n -> if toInteger offset + toInteger n > toInteger cut then pure False else inputRead (bytesInput input) offset p n}
        throwing = (bytesInput input) {inputRead = \offset p n -> if toInteger offset + toInteger n > toInteger cut then fail "read failed" else inputRead (bytesInput input) offset p n}
    decoded <- decodeImageFrom (options defaultLimits Right) reader
    assertBool (name <> " refused when a read past " <> show cut <> " fails") $ isLeft decoded
    thrown <- decodeImageFrom (options defaultLimits Right) throwing
    assertBool (name <> " refused when a read past " <> show cut <> " throws") $ isLeft thrown

unit_readerKeepsTheFileOutOfTheSandbox :: IO ()
unit_readerKeepsTheFileOutOfTheSandbox = do
  let noise = generateImage (\x y -> let v = fnvHash (x * 7919 + y) in PixelRGB8 (fromIntegral v) (fromIntegral $ v `shiftR` 8) (fromIntegral $ v `shiftR` 16)) 3600 3600
  jpeg <- sampledJpeg (3, 1, 1) False noise
  let fileMiB = B.length jpeg `div` 1048576
      tight = defaultLimits {memoryLimitMB = fileMiB - 1}
      eighth (w, h) = Right ((w + 7) `div` 8, (h + 7) `div` 8)
  assertBool ("a JPEG file of " <> show fileMiB <> " MiB") $ fileMiB >= 10
  fromBytes <- decodeImage (options tight eighth) jpeg
  assertBool "the bytes of the file are decoded within the memory limit" $ isRight fromBytes
  fromReader <- decodeImageFrom (options tight eighth) $ bytesInput jpeg
  assertBool "the file is decoded from a reader within the memory limit" $ isRight fromReader
  prepared <- prepareImageFrom (PrepareOptions tight maxImagePixels (FittedWithin 300) False [PrepareDataUri 14000]) $ bytesInput jpeg
  assertBool "the file is prepared from a reader within the memory limit" $ either (const False) (all isRight) prepared
  where
    fnvHash i = foldl' (\h b -> (h `xor` b) * 16777619) (2166136261 :: Word32) [fromIntegral i, fromIntegral (i `shiftR` 8), fromIntegral (i `shiftR` 16)]

unit_preparedPngAboveSixteenBytesPerPixel :: IO ()
unit_preparedPngAboveSixteenBytesPerPixel = do
  png <- either assertFailure pure =<< Spng.encodePng (Spng.EncodeOptions 1 False Nothing) (gradient (4400, 1200))
  forM_ [128, 64] \mb ->
    prepareImage (PrepareOptions defaultLimits {memoryLimitMB = mb, timeoutMs = 0} maxImagePixels (HalvedWithin 4320) False [PrepareFile PrepareAuto 261120]) png >>= \case
      Right [Right Prepared {preparedFormat = PreparedPNG, preparedBytes}] ->
        either assertFailure (\img -> assertBool (show mb <> " MiB: within 2200x600") $ JP.dynamicMap JP.imageWidth img <= 2200 && JP.dynamicMap JP.imageHeight img <= 600) $ JP.decodePng preparedBytes
      other -> assertFailure $ show mb <> " MiB: " <> show (fmap (map $ fmap preparedFormat) other)

unit_preparedMemory :: IO ()
unit_preparedMemory = do
  progressive12 <- sampledJpeg (3, 2, 2) True $ photo (4032, 3024)
  baseline12 <- sampledJpeg (3, 2, 2) False $ photo (4032, 3024)
  progressive24 <- sampledJpeg (3, 2, 2) True $ photo (6000, 4000)
  let outputs = [PrepareFile PrepareAuto 261120, PrepareDataUri 14000]
      cases =
        [ ("12 MP progressive JPEG", progressive12, FittedWithin 2000)
        , ("12 MP baseline JPEG", baseline12, FittedWithin 2000)
        , ("24 MP progressive JPEG", progressive24, FittedWithin 2000)
        , ("12 MP progressive JPEG", progressive12, HalvedWithin 4320)
        , ("12 MP baseline JPEG", baseline12, HalvedWithin 4320)
        ]
      prepared input box mb = either (const False) (all isRight) <$> prepareImageFrom (PrepareOptions defaultLimits {memoryLimitMB = mb, timeoutMs = 0} maxImagePixels box False outputs) (bytesInput input)
      least input box lo hi
        | hi - lo <= 1 = pure hi
        | otherwise = do
            let mid = (lo + hi) `div` 2
            ok <- prepared input box mid
            if ok then least input box lo mid else least input box mid hi
  forM_ cases \(name, input, box) -> do
    fits <- prepared input box 512
    assertBool (name <> ", " <> show box <> ", prepared within 512 MiB") fits
    mb <- least input box 1 512
    putStrLn $ name <> ", " <> show box <> ": prepared within " <> show mb <> " MiB of sandbox memory"

jpegDir, pngDir, tiffDir :: FilePath
jpegDir = "../jpeg-turbo/cbits/mozjpeg/testimages"
pngDir = "../JuicyPixels-spng/cbits/libspng/tests/images"
tiffDir = "guest/libtiff/test"

maxImagePixels :: Int
maxImagePixels = 2 ^ (28 :: Int)

testFiles :: FilePath -> String -> IO [FilePath]
testFiles dir ext = map (dir </>) . sort . filter (ext `isSuffixOf`) <$> listDirectory dir

webpTestFile :: FilePath -> IO ByteString
webpTestFile name = B.readFile . (</> name) =<< getEnv "WEBP_TEST_DATA"

webpSums :: IO [(FilePath, String)]
webpSums = map md5Entry . lines . filter (/= '\r') . BC.unpack <$> webpTestFile "libwebp_tests.md5"
  where
    md5Entry line = let (md5, name) = break (== ' ') line in (drop 2 name, md5)

conformanceFiles :: [(FilePath, String)] -> [FilePath]
conformanceFiles sums = nub [file | (name, _) <- sums, let (file, ext) = splitAt (length name - 4) name, ext `elem` [".pam", ".ppm"]]

options :: Limits -> ((Int, Int) -> Either String (Int, Int)) -> DecodeOptions
options l size = DecodeOptions {limits = l, maxPixels = maxImagePixels, outputSize = size . headerSize}

sandboxedWith :: Limits -> ((Int, Int) -> Either String (Int, Int)) -> ByteString -> IO (Either String (DynamicImage, Metadata))
sandboxedWith l size input = fmap withoutHeader <$> decodeImage (options l size) input

withoutHeader :: (ImageHeader, DynamicImage, Metadata) -> (DynamicImage, Metadata)
withoutHeader (_, img, metadata) = (img, metadata)

headerSize :: ImageHeader -> (Int, Int)
headerSize ImageHeader {width, height} = (width, height)

samples :: DynamicImage -> Samples
samples = \case
  ImageY8 (Image w h v) -> ("Y8", w, h, v)
  ImageRGB8 (Image w h v) -> ("RGB8", w, h, v)
  ImageRGBA8 (Image w h v) -> ("RGBA8", w, h, v)
  ImageCMYK8 (Image w h v) -> ("CMYK8", w, h, v)
  _ -> ("other", 0, 0, V.empty)

dimensions :: DynamicImage -> (Int, Int)
dimensions image = let (_, w, h, _) = samples image in (w, h)

pngSuite :: [(String, Bool)]
pngSuite =
  [ ("basn0g08", False)
  , ("basn0g16", False)
  , ("basn4a08", True)
  , ("basn4a16", True)
  , ("basn2c08", False)
  , ("basn2c16", False)
  , ("basn6a08", True)
  , ("basn6a16", True)
  , ("basn3p08", False)
  , ("tbbn3p08", True)
  , ("tp1n3p08", True)
  , ("basi0g08", False)
  , ("basi2c08", False)
  , ("basi3p08", False)
  , ("basi4a08", True)
  , ("basi6a16", True)
  ]

fnv1a :: Word64 -> Word8 -> Word64
fnv1a h b = (h `xor` fromIntegral b) * 1099511628211

fnvOffset :: Word64
fnvOffset = 14695981039346656037

areaAverage :: Int -> (Int, Int) -> (Int, Int) -> V.Vector Word8 -> V.Vector Word8
areaAverage channels (sourceWidth, sourceHeight) (width', height') pixels = V.fromList $ concat [pixel x' y' | y' <- [0 .. height' - 1], x' <- [0 .. width' - 1]]
  where
    pixel x' y' = map (fromInteger . rounded) $ take 3 [(colour c, if channels == 4 then weight else area) | c <- [0 ..]] <> [(weight, area) | channels == 4]
      where
        covered = [(x, y, wx * wy) | (x, wx) <- overlaps sourceWidth width' x', (y, wy) <- overlaps sourceHeight height' y']
        sample x y c = toInteger $ pixels V.! ((y * sourceWidth + x) * channels + c)
        alpha x y = if channels == 4 then sample x y 3 else 1
        colour c = sum [sample x y c * alpha x y * w | (x, y, w) <- covered]
        weight = sum [alpha x y * w | (x, y, w) <- covered]
    area = toInteger $ sourceWidth * sourceHeight
    rounded (s, d) = if d == 0 then 0 else (s + d `div` 2) `div` d
    overlaps side side' i = [(x, toInteger overlap) | x <- [0 .. side - 1], let overlap = min ((x + 1) * side') ((i + 1) * side) - max (x * side') (i * side), overlap > 0]

gradient :: (Int, Int) -> Image PixelRGBA8
gradient (w, h) = generateImage (\x y -> PixelRGBA8 (fromIntegral $ x * 7 + y * 3) (fromIntegral $ x * y) (fromIntegral $ x + y * 11) (fromIntegral $ x * 5 + y * 13)) w h

adam7Passes :: [(Int, Int, Int, Int)]
adam7Passes = [(0, 0, 8, 8), (4, 0, 8, 8), (0, 4, 4, 8), (2, 0, 4, 4), (0, 2, 2, 4), (1, 0, 2, 2), (0, 1, 1, 2)]

adam7Bytes :: Int -> Int -> Int -> Int
adam7Bytes columns rows pixelBytes = sum [h * (1 + w * pixelBytes) | (x0, y0, dx, dy) <- adam7Passes, let w = (columns - x0 + dx - 1) `div` dx, let h = (rows - y0 + dy - 1) `div` dy, w > 0, h > 0]

adam7Png :: Int -> Int -> (Int -> Int -> [Word8]) -> ByteString
adam7Png columns rows pixel = pngFile [interlaced (ihdr (fromIntegral columns) (fromIntegral rows) 8 6), idat scanlines, iend]
  where
    scanlines = B.pack $ concat [0 : concatMap (`pixel` y) [x0, x0 + dx .. columns - 1] | (x0, y0, dx, dy) <- adam7Passes, x0 < columns, y <- [y0, y0 + dy .. rows - 1]]

plainPng :: Int -> Int -> (Int -> Int -> [Word8]) -> ByteString
plainPng columns rows pixel = pngFile [ihdr (fromIntegral columns) (fromIntegral rows) 8 6, idat scanlines, iend]
  where
    scanlines = B.pack $ concat [0 : concatMap (`pixel` y) [0 .. columns - 1] | y <- [0 .. rows - 1]]

interlaced :: (ByteString, ByteString) -> (ByteString, ByteString)
interlaced (name, body) = (name, B.init body <> "\1")

pngFile :: [(ByteString, ByteString)] -> ByteString
pngFile chunks = "\x89PNG\r\n\x1a\n" <> foldMap pngChunk chunks
  where
    pngChunk (name, body) = word32 (fromIntegral $ B.length body) <> name <> body <> word32 (crc32 $ name <> body)

ihdr :: Word32 -> Word32 -> Word8 -> Word8 -> (ByteString, ByteString)
ihdr columns rows depth colorType = ("IHDR", word32 columns <> word32 rows <> B.pack [depth, colorType, 0, 0, 0])

idat :: ByteString -> (ByteString, ByteString)
idat scanlines = ("IDAT", BL.toStrict $ Z.compress $ BL.fromStrict scanlines)

iccp :: ByteString -> (ByteString, ByteString)
iccp profile = ("iCCP", "Display P3\0\0" <> BL.toStrict (Z.compress $ BL.fromStrict profile))

iend :: (ByteString, ByteString)
iend = ("IEND", "")

assertCutOffPng :: String -> ((Int, Int) -> Either String (Int, Int)) -> ByteString -> IO ()
assertCutOffPng name size png = do
  let decode = fmap (fmap (samples . fst)) . sandboxedWith defaultLimits size
  full <- decode png >>= either assertFailure pure
  forM_ [0 .. B.length png - 1] \n -> do
    cut <- decode $ B.take n png
    if n < pixelsEnd
      then assertBool (name <> " cut to " <> show n <> " bytes decoded") $ isLeft cut
      else assertEqual (name <> " cut to " <> show n <> " bytes, after the data of its last IDAT chunk") (Right full) cut
  where
    pixelsEnd = maximum [at + 8 + len | (at, len, kind) <- chunks 8, kind == "IDAT"]
    chunks at
      | at + 8 > B.length png = []
      | otherwise = let len = B.foldl' (\n b -> n * 256 + fromIntegral b) 0 (B.take 4 $ B.drop at png) in (at, len, B.take 4 $ B.drop (at + 4) png) : chunks (at + 12 + len)

word32 :: Word32 -> ByteString
word32 = BL.toStrict . BB.toLazyByteString . BB.word32BE

crc32 :: ByteString -> Word32
crc32 = complement . B.foldl' (\c b -> iterate step (c `xor` fromIntegral b) !! 8) 0xffffffff
  where
    step c = if testBit c 0 then 0xedb88320 `xor` shiftR c 1 else shiftR c 1

flipByte :: Int -> ByteString -> ByteString
flipByte i input = B.take i input <> B.singleton (complement $ B.index input i) <> B.drop (i + 1) input

flipBit :: Int -> Int -> ByteString -> ByteString
flipBit i k input = B.take i input <> B.singleton (complementBit (B.index input i) k) <> B.drop (i + 1) input

jpegImage :: Image PixelRGB8
jpegImage = generateImage (\x y -> PixelRGB8 (fromIntegral x) (fromIntegral y) (fromIntegral (x * y))) 37 23

markerOffset :: ByteString -> ByteString -> Int
markerOffset marker = B.length . fst . B.breakSubstring marker

scanStart :: ByteString -> Int
scanStart jpeg = sos + 2 + fromIntegral (B.index jpeg (sos + 2)) * 256 + fromIntegral (B.index jpeg (sos + 3))
  where
    sos = markerOffset "\xFF\xDA" jpeg

cJpeg :: (Ptr (Ptr CUChar) -> IO CULong) -> IO ByteString
cJpeg make = alloca \jpegPtr -> do
  size <- make jpegPtr
  jpeg <- peek jpegPtr
  B.packCStringLen (castPtr jpeg, fromIntegral size) `finally` free jpeg

foreign import ccall "progressive_jpeg" progressiveJpeg :: Ptr (Ptr CUChar) -> IO CULong

foreign import ccall "lossless_jpeg" losslessJpeg :: Ptr (Ptr CUChar) -> IO CULong

foreign import ccall "rgb_jpeg" rgbJpeg :: Ptr Word8 -> CInt -> CInt -> CInt -> Ptr (Ptr CUChar) -> IO CULong

foreign import ccall "cmyk_jpeg" cmykJpeg :: Ptr Word8 -> CInt -> CInt -> CInt -> Ptr (Ptr CUChar) -> IO CULong

foreign import ccall "sampled_jpeg" sampledJpegC :: Ptr Word8 -> CInt -> CInt -> CInt -> CInt -> CInt -> CInt -> Ptr (Ptr CUChar) -> IO CULong

baselineJpeg :: Int -> Image PixelRGB8 -> IO ByteString
baselineJpeg restartRows Image {imageWidth, imageHeight, imageData} =
  V.unsafeWith imageData \pixels -> cJpeg $ rgbJpeg pixels (fromIntegral imageWidth) (fromIntegral imageHeight) (fromIntegral restartRows)

sampledJpeg :: (Int, Int, Int) -> Bool -> Image PixelRGB8 -> IO ByteString
sampledJpeg (components, h, v) progressive Image {imageWidth, imageHeight, imageData} =
  V.unsafeWith input \pixels ->
    cJpeg $ sampledJpegC pixels (fromIntegral imageWidth) (fromIntegral imageHeight) (fromIntegral components) (fromIntegral h) (fromIntegral v) (if progressive then 1 else 0)
  where
    input = if components == 1 then V.generate (imageWidth * imageHeight) \i -> imageData V.! (3 * i + 1) else imageData

palettePng :: (Int, Int) -> ByteString
palettePng (w, h) = pngFile [ihdr (fromIntegral w) (fromIntegral h) 8 3, ("PLTE", colours), ("tRNS", B.pack [fromIntegral (i * 3) | i <- [0 .. 85 :: Int]]), idat scanlines, iend]
  where
    colours = B.pack $ concat [[fromIntegral i, fromIntegral (255 - i), fromIntegral (i * 7)] | i <- [0 .. 255 :: Int]]
    scanlines = B.pack $ concat [0 : [fromIntegral (x + y * 3) | x <- [0 .. w - 1]] | y <- [0 .. h - 1]]

screen :: (Int, Int) -> Image PixelRGBA8
screen (w, h) = generateImage pixel w h
  where
    pixel x y
      | y `mod` 24 < 2 && x `mod` 7 < 4 = PixelRGBA8 30 30 30 255
      | otherwise = PixelRGBA8 (fromIntegral $ 40 * (x `div` 640)) (fromIntegral $ 50 * (y `div` 480)) 230 255

jpegOfSize :: (Int, Int) -> ByteString -> ByteString
jpegOfSize (w, h) jpeg = go 2
  where
    go i
      | B.index jpeg (i + 1) `elem` [0xC0, 0xC1, 0xC2] = B.take (i + 5) jpeg <> be16 h <> be16 w <> B.drop (i + 9) jpeg
      | otherwise = go (i + 2 + 256 * fromIntegral (B.index jpeg (i + 2)) + fromIntegral (B.index jpeg (i + 3)))
    be16 v = B.pack [fromIntegral (v `shiftR` 8), fromIntegral v]

largePng :: IO ByteString
largePng = either fail pure =<< Spng.encodePng (Spng.EncodeOptions 1 False Nothing) image
  where
    image = generateImage (\x y -> PixelRGBA8 (fromIntegral x) (fromIntegral y) 0 255) 4096 4096

netpbmFile :: DynamicImage -> Maybe (String, ByteString)
netpbmFile = \case
  ImageRGB8 Image {imageWidth, imageHeight, imageData} ->
    Just (".ppm", BC.pack ("P6\n" <> show imageWidth <> " " <> show imageHeight <> "\n255\n") <> bytes imageData)
  ImageRGBA8 Image {imageWidth, imageHeight, imageData} ->
    Just (".pam", BC.pack ("P7\nWIDTH " <> show imageWidth <> "\nHEIGHT " <> show imageHeight <> "\nDEPTH 4\nMAXVAL 255\nTUPLTYPE RGB_ALPHA\nENDHDR\n") <> bytes imageData)
  _ -> Nothing

photo :: (Int, Int) -> Image PixelRGB8
photo (w, h) = generateImage (\x y -> PixelRGB8 (shade x y 0 $ x `div` 20) (shade x y 1 $ y `div` 20) (shade x y 2 $ (x + y) `div` 40)) w h
  where
    shade x y c level = fromIntegral $ level + (((y * w + x) * 3 + c) * 2654435761) `shiftR` 27 .&. 31

alphaFile :: DynamicImage -> Maybe ByteString
alphaFile = \case
  ImageRGBA8 Image {imageWidth, imageHeight, imageData} ->
    Just $ BC.pack ("P5\n" <> show imageWidth <> " " <> show imageHeight <> "\n255\n") <> bytes (V.generate (imageWidth * imageHeight) \i -> imageData V.! (4 * i + 3))
  _ -> Nothing

bytes :: V.Vector Word8 -> ByteString
bytes v = let (pixels, size) = V.unsafeToForeignPtr0 v in BI.fromForeignPtr pixels 0 size

md5Hex :: ByteString -> String
md5Hex = BC.unpack . BL.toStrict . BB.toLazyByteString . BB.byteStringHex . MD5.hash

animation :: (Int, Int) -> [((Int, Int), (Int, Int), ByteString)] -> ByteString
animation size frames = webpAnimation 0 size [(offset, frameSize, 0, 100, B.drop 12 still) | (offset, frameSize, still) <- frames]

huffmanGroups :: Int -> ByteString
huffmanGroups groups = riff [chunk "VP8L" $ bits stream <> B.replicate 8 0]
  where
    side = 1024
    stream =
      [(0x2f, 8), (side - 1, 14), (side - 1, 14), (1, 1), (0, 3)]
        <> transform 0
        <> transform 1
        <> [(0, 1), (0, 1), (1, 1), (0, 3), (0, 1)]
        <> byteCode
        <> byteCode
        <> concatMap simpleCode [0, 0, 0]
        <> concat [[(reversed (g .&. 0xff), 8), (reversed (g `shiftR` 8), 8)] | i <- [0 .. (side `div` 4) ^ (2 :: Int) - 1], let g = i `mod` groups]
        <> concatMap (trivialGroup . (.&. 0xff)) [0 .. groups - 1]
    transform t = [(1, 1), (t, 2), (0, 3), (0, 1)] <> trivialGroup 0
    trivialGroup green = concatMap simpleCode [green, 64, 32, 255, 0]
    simpleCode symbol = [(1, 1), (0, 1), (1, 1), (symbol, 8)]
    byteCode =
      [(0, 1), (8, 4)]
        <> [(fromEnum (s == 8 || s == 16), 3) | s <- [17, 18, 0, 1, 2, 3, 4, 5, 16, 6, 7, 8 :: Int]]
        <> [(1, 1), (2, 3), (42, 6), (0, 1)]
        <> concat (replicate 42 [(1, 1), (3, 2)])
        <> [(1, 1), (0, 2)]
    reversed v = foldl (\r i -> r .|. (((v `shiftR` i) .&. 1) `shiftL` (7 - i))) 0 [0 .. 7]

bits :: [(Int, Int)] -> ByteString
bits = B.pack . go (0 :: Word64) (0 :: Int)
  where
    go acc n fields
      | n >= 8 = fromIntegral acc : go (acc `shiftR` 8) (n - 8) fields
      | otherwise = case fields of
          (v, k) : rest -> go (acc .|. (fromIntegral v `shiftL` n)) (n + k) rest
          [] -> [fromIntegral acc | n > 0]

riff :: [ByteString] -> ByteString
riff chunks = "RIFF" <> le 4 (4 + B.length body) <> "WEBP" <> body
  where
    body = B.concat chunks

vp8x :: Word8 -> (Int, Int) -> ByteString
vp8x flags (w, h) = chunk "VP8X" $ B.pack [flags, 0, 0, 0] <> le 3 (w - 1) <> le 3 (h - 1)

chunk :: ByteString -> ByteString -> ByteString
chunk fourcc payload = fourcc <> le 4 (B.length payload) <> payload <> B.replicate (B.length payload `mod` 2) 0

bytesInput :: ByteString -> Input
bytesInput bytes = Input {inputSize = fromIntegral $ B.length bytes, inputRead}
  where
    inputRead offset destination size
      | toInteger offset + toInteger size > toInteger (B.length bytes) = pure False
      | otherwise = True <$ BU.unsafeUseAsCString (B.drop (fromIntegral offset) bytes) \source -> copyBytes destination (castPtr source) size

le :: Int -> Int -> ByteString
le n v = B.pack [fromIntegral (v `shiftR` (8 * i)) | i <- [0 .. n - 1]]

be :: Int -> Int -> ByteString
be n = B.reverse . le n

readMediaBytes :: ByteString -> IO (Either MediaError Media)
readMediaBytes = readMediaWith defaultLimits {memoryLimitMB = 64}

readMediaWith :: Limits -> ByteString -> IO (Either MediaError Media)
readMediaWith l bytes = fst <$> readMediaCountedWith l bytes

readMediaCounted :: ByteString -> IO (Either MediaError Media, Int)
readMediaCounted = readMediaCountedWith defaultLimits {memoryLimitMB = 64}

readMediaCountedWith :: Limits -> ByteString -> IO (Either MediaError Media, Int)
readMediaCountedWith l bytes = do
  requests <- newIORef (0 :: Word64, 0)
  r <- readMedia l (fromIntegral $ B.length bytes) \offset n -> do
    (end, total) <- readIORef requests
    assertBool ("request at " <> show offset <> " before " <> show end) $ offset >= end
    writeIORef requests (offset + fromIntegral n, total + n)
    pure $ B.take n $ B.drop (fromIntegral offset) bytes
  (r,) . snd <$> readIORef requests

box :: ByteString -> ByteString -> ByteString
box kind payload = be 4 (8 + B.length payload) <> kind <> payload

ftyp :: ByteString
ftyp = box "ftyp" $ "isom" <> be 4 512 <> "isomiso2avc1mp41"

mdat :: Int -> ByteString
mdat n = box "mdat" $ B.replicate n 0

moov :: Int -> Int -> [ByteString] -> ByteString
moov timescale duration traks = box "moov" $ mvhdBox timescale duration <> B.concat traks

mvhdBox :: Int -> Int -> ByteString
mvhdBox timescale duration = box "mvhd" $ "\0\0\0\0" <> be 4 0 <> be 4 0 <> be 4 timescale <> be 4 duration <> B.replicate 80 0

tkhd :: [Int] -> (Int, Int) -> ByteString
tkhd matrix (w, h) = box "tkhd" $ "\0\0\0\3" <> B.replicate 36 0 <> foldMap (be 4) matrix <> be 4 (w * 65536) <> be 4 (h * 65536)

rotation0, rotation90, rotation180, rotation270 :: [Int]
rotation0 = [0x10000, 0, 0, 0, 0x10000, 0, 0, 0, 0x40000000]
rotation90 = [0, 0x10000, 0, -0x10000, 0, 0, 0, 0, 0x40000000]
rotation180 = [-0x10000, 0, 0, 0, -0x10000, 0, 0, 0, 0x40000000]
rotation270 = [0, -0x10000, 0, 0x10000, 0, 0, 0, 0, 0x40000000]

trak :: ByteString -> ByteString -> Int -> ByteString -> ByteString
trak handler header duration entry = trakStsd handler header duration $ stsdBox 1 [entry]

trakStsd :: ByteString -> ByteString -> Int -> ByteString -> ByteString
trakStsd handler header duration stsd = box "trak" $ header <> box "mdia" (mdhd <> hdlr <> box "minf" (box "stbl" stsd))
  where
    mdhd = box "mdhd" $ "\0\0\0\0" <> be 4 0 <> be 4 0 <> be 4 1000 <> be 4 duration <> be 4 0
    hdlr = box "hdlr" $ "\0\0\0\0" <> be 4 0 <> handler <> B.replicate 13 0

stsdBox :: Int -> [ByteString] -> ByteString
stsdBox count entries = box "stsd" $ "\0\0\0\0" <> be 4 count <> B.concat entries

videoTrak :: [Int] -> (Int, Int) -> ByteString -> ByteString
videoTrak = videoTrakWith 2500

videoTrakWith :: Int -> [Int] -> (Int, Int) -> ByteString -> ByteString
videoTrakWith duration matrix size fourcc = trak "vide" (tkhd matrix size) duration (visualEntry fourcc (64, 48))

visualEntry :: ByteString -> (Int, Int) -> ByteString
visualEntry fourcc (w, h) = box fourcc $ B.replicate 6 0 <> be 2 1 <> B.replicate 16 0 <> be 2 w <> be 2 h <> B.replicate 50 0

audioTrak :: ByteString -> ByteString
audioTrak = audioTrakWith 1000

audioTrakWith :: Int -> ByteString -> ByteString
audioTrakWith = trak "soun" (tkhd rotation0 (0, 0))

textTrak :: ByteString
textTrak = textTrakWith 1000

textTrakWith :: Int -> ByteString
textTrakWith duration = trak "text" (tkhd rotation0 (0, 0)) duration (box "tx3g" $ B.replicate 30 0)

mp4a :: Int -> Int -> ByteString -> ByteString
mp4a version objectType config = box "mp4a" $ B.replicate 6 0 <> be 2 1 <> be 2 version <> B.replicate (18 + extra) 0 <> esds objectType config
  where
    extra = case version of
      1 -> 16
      2 -> 36
      _ -> 0

quickTimeMp4a :: Int -> ByteString -> ByteString
quickTimeMp4a objectType config = box "mp4a" $ B.replicate 6 0 <> be 2 1 <> be 2 1 <> B.replicate 34 0 <> box "wave" (box "frma" "mp4a" <> box "mp4a" (be 4 0) <> esds objectType config)

esds :: Int -> ByteString -> ByteString
esds objectType config = box "esds" $ "\0\0\0\0" <> descriptor 3 (be 2 1 <> "\0" <> descriptor 4 (B.pack [fromIntegral objectType, 0x15] <> B.replicate 11 0 <> specific))
  where
    descriptor tag body = B.pack [tag, 0x80, 0x80, 0x80, fromIntegral $ B.length body] <> body
    specific = if B.null config then "" else descriptor 5 config

aacLC :: ByteString
aacLC = "\x12\x10"

heAacV2 :: ByteString
heAacV2 = "\xEA\x10"

videoOf :: ByteString -> Int -> Int -> Rotation -> Track
videoOf codec w h = VideoTrack (Codec codec) . VideoShape w h

audioOf :: ByteString -> Track
audioOf = AudioTrack . Codec

textOf :: ByteString -> Track
textOf = TextTrack . Codec

ebmlId :: Int -> ByteString
ebmlId = B.dropWhile (== 0) . be 4

ebmlElement :: Int -> ByteString -> ByteString
ebmlElement i payload = ebmlId i <> "\x01" <> be 7 (B.length payload) <> payload

ebmlUint :: Int -> Int -> ByteString
ebmlUint i = ebmlElement i . be 4

matroskaHeader :: ByteString -> ByteString
matroskaHeader docType = ebmlElement 0x1A45DFA3 $ ebmlUint 0x4286 1 <> ebmlElement 0x4282 docType

unknownSegment :: ByteString -> ByteString
unknownSegment body = ebmlId 0x18538067 <> "\x01\xFF\xFF\xFF\xFF\xFF\xFF\xFF" <> body

matroskaTrack :: Int -> ByteString -> [(Int, Int)] -> ByteString
matroskaTrack kind codec videoFields = ebmlElement 0xAE $ ebmlUint 0x83 kind <> ebmlElement 0x86 codec <> videoElement
  where
    videoElement
      | null videoFields = ""
      | otherwise = ebmlElement 0xE0 $ foldMap (uncurry ebmlUint) videoFields

projectedTrack :: Int -> (Double, Double, Double) -> ByteString
projectedTrack projectionType (yaw, pitch, roll) =
  ebmlElement 0xAE $ ebmlUint 0x83 1 <> ebmlElement 0x86 "V_VP9" <> ebmlElement 0xE0 (ebmlUint 0xB0 320 <> ebmlUint 0xBA 240 <> ebmlElement 0x7670 projection)
  where
    projection = ebmlUint 0x7671 projectionType <> pose 0x7673 yaw <> pose 0x7674 pitch <> pose 0x7675 roll
    pose i = ebmlElement i . be 8 . fromIntegral . castDoubleToWord64

timed :: IO a -> IO (a, Double)
timed action = do
  start <- sandboxNowNs
  result <- action
  end <- sandboxNowNs
  pure (result, fromIntegral (end - start) / 1e9)

foreign import ccall unsafe "sandbox_now_ns" sandboxNowNs :: IO Word64

readFrame :: Frames -> PixelFormat -> (Int, Int) -> IO (Either String (V.Vector Word8, Int))
readFrame frames pixelFormat (w, h) = do
  buffer <- VM.new (w * h * 4)
  duration <- VM.unsafeWith buffer \p -> nextFrame frames pixelFormat p (w * 4)
  pixels <- V.freeze buffer
  pure $ (pixels,) <$> duration

sandboxFrames :: ((Int, Int) -> (Int, Int)) -> ByteString -> IO (Either String (ImageHeader, [(V.Vector Word8, Int)]))
sandboxFrames scale input = (>>= \(header, decoded) -> (header,) <$> sequence decoded) <$> sandboxFrameResults scale input

sandboxFrameResults :: ((Int, Int) -> (Int, Int)) -> ByteString -> IO (Either String (ImageHeader, [Either String (V.Vector Word8, Int)]))
sandboxFrameResults scale input =
  openFrames (options defaultLimits (Right . scale)) (const Animation) input >>= \case
    Left e -> pure $ Left e
    Right frames -> do
      let header@ImageHeader {frameCount} = framesHeader frames
      decoded <- replicateM frameCount $ readFrame frames PremultipliedRGBA (framesSize frames)
      closeFrames frames
      pure $ Right (header, upToFailure decoded)

upToFailure :: [Either e a] -> [Either e a]
upToFailure results = let (decoded, failures) = span isRight results in decoded <> take 1 failures

premultipliedImage :: DynamicImage -> V.Vector Word8
premultipliedImage = premultipliedSamples . imageData . JP.convertRGBA8

premultipliedSamples :: V.Vector Word8 -> V.Vector Word8
premultipliedSamples rgba = V.imap channel rgba
  where
    channel i c
      | i `mod` 4 == 3 = c
      | otherwise = fromIntegral ((fromIntegral c * fromIntegral (rgba V.! (i - i `mod` 4 + 3)) + 127) `div` (255 :: Int))

swapRedBlue :: V.Vector Word8 -> V.Vector Word8
swapRedBlue rgba = V.imap (\i _ -> rgba V.! (i - i `mod` 4 + [2, 1, 0, 3] !! (i `mod` 4))) rgba

halve :: (Int, Int) -> (Int, Int)
halve (w, h) = (max 1 $ w `div` 2, max 1 $ h `div` 2)

frameScales :: [(Int, Int) -> (Int, Int)]
frameScales = [id, halve, \(w, h) -> (min 11 w, min 7 h)]

halfDifferences :: Int -> V.Vector Word8 -> V.Vector Word8 -> V.Vector Double
halfDifferences w canvas = V.imap deviation
  where
    half = w `div` 2
    deviation i s = abs (sum [sample (2 * x + dx) (2 * y + dy) | dx <- [0, 1], dy <- [0, 1]] / 4 - fromIntegral s)
      where
        (pixel, c) = i `divMod` 4
        (y, x) = pixel `divMod` half
        sample x' y' = fromIntegral (canvas V.! ((y' * w + x') * 4 + c))

webpAnimations :: IO [ByteString]
webpAnimations = do
  stills <- mapM still . conformanceFiles =<< webpSums
  pure $ map conformanceAnimation $ chunksOf 4 stills
  where
    still file = do
      webp <- webpTestFile file
      decodeImage (options defaultLimits Right) webp >>= either (assertFailure . ((file <> ": ") <>)) (\(header, _, _) -> pure (headerSize header, imageChunks webp))
    conformanceAnimation group =
      let placed = zip4 [(0, 0), (2, 0), (0, 2), (4, 4)] [0, 1, 2, 3] animationDurations group
          extent (x, y) (w, h) = (x + w, y + h)
          sides = [extent offset size | (offset, _, _, (size, _)) <- placed]
          canvas = (evenSide $ maximum $ map fst sides, evenSide $ maximum $ map snd sides)
       in webpAnimation animationLoops canvas [(offset, size, flags, duration, payload) | (offset, flags, duration, (size, payload)) <- placed]
    evenSide n = n + n `mod` 2
    chunksOf n = takeWhile (not . null) . map (take n) . iterate (drop n)

animationDurations :: [Int]
animationDurations = [100, 0, 10, 1000]

animationLoops :: Int
animationLoops = 3

webpAnimation :: Int -> (Int, Int) -> [((Int, Int), (Int, Int), Word8, Int, ByteString)] -> ByteString
webpAnimation loops size frames = riff $ [vp8x 0x12 size, chunk "ANIM" (le 4 0 <> le 2 loops)] <> map anmf frames
  where
    anmf ((x, y), (w, h), flags, duration, payload) = chunk "ANMF" $ le 3 (x `div` 2) <> le 3 (y `div` 2) <> le 3 (w - 1) <> le 3 (h - 1) <> le 3 duration <> B.singleton flags <> payload

imageChunks :: ByteString -> ByteString
imageChunks = chunks . B.drop 12
  where
    chunks s
      | B.length s < 8 = B.empty
      | otherwise = (if B.take 4 s `elem` ["ALPH", "VP8 ", "VP8L"] then B.take total s else B.empty) <> chunks (B.drop total s)
      where
        size = B.foldr' (\b n -> n * 256 + fromIntegral b) 0 (B.take 4 $ B.drop 4 s)
        total = 8 + size + size `mod` 2

gifOf :: (Int, Int) -> GifLooping -> [GifFrame] -> ByteString
gifOf (w, h) looping frames =
  either error BL.toStrict $ encodeComplexGifImage GifEncode {geWidth = w, geHeight = h, gePalette = Just gifPalette, geBackground = Nothing, geLooping = looping, geFrames = frames}

gifPalette :: Palette
gifPalette = generateImage (\i _ -> PixelRGB8 (fromIntegral i) (fromIntegral $ i * 7) (fromIntegral $ i * 13)) 256 1

gifFrame :: (Int, Int) -> (Int, Int) -> Maybe Int -> GifDisposalMethod -> (Int -> Int -> Pixel8) -> GifFrame
gifFrame (x, y) (w, h) transparent disposal pixel =
  GifFrame {gfXOffset = x, gfYOffset = y, gfPalette = Nothing, gfTransparent = transparent, gfDelay = 4, gfDisposal = disposal, gfPixels = generateImage pixel w h}

gifNoise :: Int -> Int -> Pixel8
gifNoise x y = fromIntegral ((x * 1103515245 + y * 12345 + x * y * 2654435761) `shiftR` 11)

generatedGifs :: [ByteString]
generatedGifs =
  [ gifOf
      (64, 48)
      LoopingForever
      [ gifFrame (0, 0) (64, 48) Nothing DisposalDoNot \x y -> fromIntegral (x * 3 + y * 5)
      , gifFrame (8, 4) (20, 10) (Just 9) DisposalRestoreBackground \x y -> fromIntegral (x * y `mod` 17)
      , gifFrame (30, 20) (30, 20) (Just 0) DisposalRestorePrevious \x y -> fromIntegral ((x + y) `mod` 5)
      , gifFrame (1, 1) (10, 10) Nothing DisposalAny \x y -> fromIntegral (x `xor` y)
      ]
  , gifOf (301, 199) (LoopingRepeat 2) [gifFrame (0, 0) (301, 199) (Just 255) DisposalRestoreBackground \x y -> fromIntegral (x * 31 + y * 17 + k) | k <- [0, 64, 128]]
  ]

gifWiderThanCanvas :: Int -> ByteString
gifWiderThanCanvas repeats = "GIF89a" <> le 2 16 <> le 2 16 <> B.pack [0xF0, 0, 0, 0, 0, 0, 255, 255, 255] <> image (1, 1) [(4, 3), (0, 3), (5, 3)] <> image (65535, 65535) run <> ";"
  where
    image (w, h) codes = "," <> le 2 0 <> le 2 0 <> le 2 w <> le 2 h <> B.pack [0, 2] <> foldMap block (chunksOf 255 $ bits codes) <> B.singleton 0
    block part = B.singleton (fromIntegral $ B.length part) <> part
    run = (4, 3) : longer 0 (6 :: Int) 3 <> replicate repeats (4095, 12) <> [(5, 12)]
    longer code next size = (code, size) : if code == 4095 then [] else longer (if code == 0 then 6 else code + 1) next' size'
      where
        next' = min 4096 (next + 1)
        size' = if next < 4096 && next' == 2 ^ size + 1 && size < 12 then size + 1 else size
    chunksOf n s = takeWhile (not . B.null) [B.take n $ B.drop i s | i <- [0, n ..]]

type Conf = [(String, [(String, String)])]

parseConf :: String -> Conf
parseConf = reverse . map (fmap reverse) . foldl' entry [] . lines
  where
    entry sections line = case trim line of
      '[' : name -> (takeWhile (/= ']') name, []) : sections
      setting'
        | (key, '=' : value) <- break (== '=') setting', (name, settings) : others <- sections -> (name, (trim key, trim value) : settings) : others
      _ -> sections
    trim = dropWhileEnd isSpace . dropWhile isSpace

lookupSetting :: Conf -> String -> String -> Maybe String
lookupSetting conf section key = lookup section conf >>= lookup key

setting :: Conf -> String -> String -> String
setting conf section = fromMaybe "" . lookupSetting conf section

expectedFrames :: Conf -> [String]
expectedFrames conf = words [if c == ',' then ' ' else c | c <- setting conf "config" "frames"]

expectedPixels :: FilePath -> Conf -> String -> IO (V.Vector Word8)
expectedPixels dir conf frame =
  maybe (assertFailure $ frame <> ": no expected pixels") (fmap (premultipliedSamples . V.fromList . B.unpack) . B.readFile . (dir </>)) $ lookupSetting conf frame "pixels"

gifSeparateImages :: [(String, (Int, [Int]))]
gifSeparateImages =
  [ ("dispose-restore-previous", (5, [1, 2, 3, 4]))
  , ("animation-multi-image", (7, [0, 2, 4, 6]))
  , ("animation-multi-image-explicit-zero-delay", (7, [0, 2, 4, 6]))
  , ("images-combine", (4, [3]))
  , ("images-overlap", (2, [1]))
  , ("high-color", (4, [3]))
  ]

gifDeviations :: [String]
gifDeviations =
  [ "no-data"
  , "image-zero-width"
  , "image-zero-height"
  , "image-zero-size"
  , "image-overlap-bg"
  , "image-outside-bg"
  , "invalid-colors"
  , "max-width"
  , "max-height"
  , "max-codes"
  , "plain-text"
  , "gif87a-animation"
  ]

juicyBitmaps :: [(String, ByteString)]
juicyBitmaps =
  [ ("24-bit", BL.toStrict $ JP.encodeBitmap $ photo (37, 23))
  , ("32-bit with alpha", BL.toStrict $ JP.encodeBitmap $ gradient (37, 23))
  , ("8-bit grey", BL.toStrict $ JP.encodeBitmap (generateImage (\x y -> fromIntegral (x * 5 + y * 3)) 37 23 :: Image Pixel8))
  ]

craftedBitmaps :: [(String, ByteString)]
craftedBitmaps =
  [ ("16-bit 5-6-5, top-down, bit fields after the header", bitmap (bitmapInfo (3, -2) 16 3 0) (foldMap (le 4) [0xF800, 0x07E0, 0x001F]) (foldMap (le 2) [0xFFFF, 0x18E3, 0, 0, 0xF800, 0x07E0, 0x001F, 0]))
  , ("1-bit OS/2", bitmap (le 4 12 <> le 2 9 <> le 2 2 <> le 2 1 <> le 2 1) (B.pack [0, 0, 0, 255, 255, 255]) (B.pack [0xAA, 0x80, 0, 0, 0x55, 0, 0, 0]))
  , ("8-bit RLE", bitmap (bitmapInfo (4, 2) 8 1 2) (B.pack [10, 20, 30, 0, 40, 50, 60, 0]) (B.pack [4, 1, 0, 0, 2, 0, 2, 1, 0, 1]))
  ]

bitmap :: ByteString -> ByteString -> ByteString -> ByteString
bitmap info table pixels = "BM" <> le 4 (14 + B.length body) <> le 4 0 <> le 4 (14 + B.length info + B.length table) <> body
  where
    body = info <> table <> pixels

bitmapInfo :: (Int, Int) -> Int -> Int -> Int -> ByteString
bitmapInfo (w, h) bitCount compression colours = le 4 40 <> le 4 w <> le 4 h <> le 2 1 <> le 2 bitCount <> le 4 compression <> B.replicate 12 0 <> le 4 colours <> le 4 0

juicyTiffs :: [(String, ByteString)]
juicyTiffs =
  [ ("8-bit grey", tiff (generateImage (\x y -> fromIntegral (x * 5 + y * 3)) 37 23 :: Image Pixel8))
  , ("8-bit grey with alpha", tiff $ greyAlpha (37, 23))
  , ("24-bit", tiff $ photo (37, 23))
  , ("32-bit with alpha", tiff $ gradient (37, 23))
  , ("16-bit grey", tiff (generateImage (\x y -> level (x * 5 + y * 3)) 37 23 :: Image Pixel16))
  , ("48-bit", tiff $ generateImage (\x y -> PixelRGB16 (level $ x * 7) (level $ y * 11) (level $ (x + y) * 4)) 37 23)
  , ("64-bit with alpha", tiff $ generateImage (\x y -> PixelRGBA16 (level $ x * 7) (level $ y * 11) (level $ (x + y) * 4) (level $ x * 5 + y * 13)) 37 23)
  ]
  where
    tiff image = BL.toStrict $ JP.encodeTiff image
    level v = 257 * fromIntegral (v `mod` 256)

greyAlpha :: (Int, Int) -> Image PixelYA8
greyAlpha (w, h) = generateImage (\x y -> PixelYA8 (fromIntegral $ x * 5 + y * 3) (fromIntegral $ x * 7 + y * 11)) w h

craftedTiffs :: [(String, (Int, Int), ByteString, [Word8])]
craftedTiffs =
  [ ("big-endian RGB in two strips", (3, 2), tiffFile BigEndian strips (rgbTags <> [(278, 3, [1])]) [B.pack $ take 9 rgbSamples, B.pack $ drop 9 rgbSamples], opaque rgbSamples)
  , ("LZW RGB", (3, 2), tiffFile LittleEndian strips (rgbTags <> [(259, 3, [5])]) [lzwLiterals rgbSamples], opaque rgbSamples)
  , ("PackBits grey", (6, 1), tiffFile LittleEndian strips (basicTags (6, 1) [8] 1 <> [(259, 3, [32773])]) [B.pack [0xFD, 5, 1, 9, 8]], opaque $ concatMap (replicate 3) [5, 5, 5, 5, 9, 8])
  , ("tiled RGB", (3, 2), tiffFile LittleEndian tiles (rgbTags <> [(322, 3, [16]), (323, 3, [16])]) [tile], opaque rgbSamples)
  , ("RGB in separate planes", (3, 2), tiffFile LittleEndian strips (rgbTags <> [(284, 3, [2])]) [B.pack [s | (i, s) <- zip [0 :: Int ..] rgbSamples, i `mod` 3 == c] | c <- [0 .. 2]], opaque rgbSamples)
  , ("8-bit palette", (3, 2), tiffFile LittleEndian strips (basicTags (3, 2) [8] 3 <> [(320, 3, concatMap (map (257 *)) $ transpose $ map paletteEntry [0 .. 255])]) [B.pack [0, 1, 2, 253, 254, 255]], opaque $ concatMap (map fromIntegral . paletteEntry) [0, 1, 2, 253, 254, 255])
  , ("1-bit min-is-white", (3, 2), tiffFile LittleEndian strips (basicTags (3, 2) [1] 0) [B.pack [0xA0, 0x40]], opaque $ concatMap (replicate 3) [0, 255, 0, 255, 0, 255])
  , ("8-bit grey with associated alpha", (3, 2), tiffFile LittleEndian strips (basicTags (3, 2) [8, 8] 1 <> [(338, 3, [1])]) [B.pack [10, 20, 0, 0, 30, 30, 5, 255, 100, 200, 1, 2]], [10, 10, 10, 20, 0, 0, 0, 0, 30, 30, 30, 30, 5, 5, 5, 255, 100, 100, 100, 200, 1, 1, 1, 2])
  , ("orientation 6, rows as stored", (3, 2), tiffFile LittleEndian strips (rgbTags <> [(274, 3, [6])]) [B.pack rgbSamples], opaque rgbSamples)
  , ("Adobe Deflate RGB", (3, 2), tiffFile LittleEndian strips (rgbTags <> [(259, 3, [8])]) [deflated $ B.pack rgbSamples], opaque rgbSamples)
  , ("Deflate RGB with horizontal differencing", (3, 2), tiffFile LittleEndian strips (rgbTags <> [(259, 3, [32946]), (317, 3, [2])]) [deflated $ B.pack $ differenced rgbSamples], opaque rgbSamples)
  , ("32-bit float RGB, clamped", (3, 2), tiffFile LittleEndian strips (floatTags (3, 2) [32, 32, 32] 2) [float32Samples LittleEndian $ [-0.5, 1.5, 0 / 0] <> map level (drop 3 rgbSamples)], opaque $ [0, 255, 0] <> drop 3 rgbSamples)
  , ("32-bit float RGB in separate planes, big-endian", (3, 2), tiffFile BigEndian strips (floatTags (3, 2) [32, 32, 32] 2 <> [(284, 3, [2])]) [float32Samples BigEndian [level s | (i, s) <- zip [0 :: Int ..] rgbSamples, i `mod` 3 == c] | c <- [0 .. 2]], opaque rgbSamples)
  , ("16-bit float grey, clamped", (6, 1), tiffFile LittleEndian strips (floatTags (6, 1) [16] 1) [foldMap (le 2) [0x3C00, 0x3800, 0x3400, 0x7C00, 0xFC00, 0x7E00]], opaque $ concatMap (replicate 3) [255, 128, 64, 255, 0, 0])
  , ("32-bit float RGBA with a linear sRGB profile", (2, 1), tiffFile LittleEndian strips (floatTags (2, 1) [32, 32, 32, 32] 2 <> [(338, 3, [2]), profileTag linearSrgb]) [float32Samples LittleEndian $ map linear [10, 128, 250] <> [1] <> map linear [0, 64, 255] <> [level 128]], premultiplied [10, 128, 250, 255, 0, 64, 255, 128])
  , ("32-bit float RGB with a linear Display P3 profile", (2, 1), tiffFile LittleEndian strips (floatTags (2, 1) [32, 32, 32] 2 <> [profileTag $ rgbProfile linearCurve displayP3Colorants]) [float32Samples LittleEndian [0.5, 0.25, 0.1, 0.05, 0.6, 0.3]], opaque [197, 134, 80, 0, 207, 145])
  , ("32-bit float grey with a linear grey profile", (3, 1), tiffFile LittleEndian strips (floatTags (3, 1) [32] 1 <> [profileTag $ iccBytes "GRAY" [("kTRC", linearCurve)]]) [float32Samples LittleEndian $ map linear [0, 100, 200]], opaque $ concatMap (replicate 3) [0, 100, 200])
  , ("32-bit float RGBA with associated alpha", (2, 1), tiffFile LittleEndian strips (floatTags (2, 1) [32, 32, 32, 32] 2 <> [(338, 3, [1])]) [float32Samples LittleEndian [0.2, 0.1, 0.3, 0.5, 0.4, 0.4, 0.4, 0]], premultiplied [102, 51, 153, 128, 0, 0, 0, 0])
  , ("CCITT RLE", (16, 3), tiffFile LittleEndian strips (faxTags 0 2) [foldMap (aligned 8) faxRuns], opaque $ concatMap (replicate 3) faxGrey)
  , ("CCITT RLE in 16-bit words, big-endian", (16, 3), tiffFile BigEndian strips (faxTags 0 32771) [foldMap (aligned 16) faxRuns], opaque $ concatMap (replicate 3) faxGrey)
  , ("CCITT Group 3, 2-D with fill bits, least significant bit first", (16, 3), tiffFile LittleEndian strips (faxTags 0 3 <> [(266, 3, [2]), (292, 4, [5])]) [bits [(fromEnum $ c == '1', 1) | c <- group3]], opaque $ concatMap (replicate 3) faxGrey)
  , ("CCITT Group 4 min-is-black tiles", (16, 3), tiffFile LittleEndian tiles (faxTags 1 4 <> [(322, 3, [16]), (323, 3, [16])]) [msbFirst $ map (== '1') group4], opaque $ concatMap (replicate 3 . (255 -)) faxGrey)
  , ("NeXT 2-bit grey", (6, 3), tiffFile LittleEndian strips (basicTags (6, 3) [2] 1 <> [(259, 3, [32766])]) [B.pack [0, 0x1B, 0x10, 0x40, 0, 1, 0, 1, 0x60, 0x83, 3]], opaque $ concatMap (replicate 3) [0, 85, 170, 255, 0, 85, 255, 255, 255, 255, 85, 170, 170, 170, 170, 0, 0, 0])
  , ("SGILog LogL of 32-bit float samples", (3, 1), tiffFile LittleEndian strips (floatTags (3, 1) [32] 32844 <> [(259, 3, [34676])]) [B.pack [3, 0, 0x3E, 0x3F, 129, 0]], opaque $ concatMap (replicate 3) [0, 128, 181])
  ]
  where
    tile = B.concat [B.pack (take 9 $ drop (9 * row) rgbSamples) <> B.replicate 39 0 | row <- [0, 1]] <> B.replicate (48 * 14) 0
    paletteEntry i = [i, 255 - i, i * 7 `mod` 256]
    deflated = BL.toStrict . Z.compress . BL.fromStrict
    differenced = concatMap (\row -> zipWith (-) row (replicate 3 0 <> row)) . takeWhile (not . null) . map (take 9) . iterate (drop 9)
    level :: Word8 -> Float
    level v = fromIntegral v / 255
    linear :: Int -> Float
    linear v = let s = fromIntegral v / 255 :: Double in realToFrac $ if s <= 0.04045 then s / 12.92 else ((s + 0.055) / 1.055) ** 2.4
    premultiplied = V.toList . premultipliedSamples . V.fromList
    linearSrgb = rgbProfile linearCurve [(0x6FA2, 0x38F5, 0x0390), (0x6299, 0xB785, 0x18DA), (0x24A0, 0x0F84, 0xB6CF)]
    linearCurve = gammaCurve 0x10000
    faxTags photometric compression = basicTags (16, 3) [1] photometric <> [(259, 3, [compression])]
    (white1, white4, white5, black10, black11) = ("000111", "1011", "1100", "0000100", "0000101")
    (horizontal, vertical, right1, left1, endOfLine) = ("001", "1", "011", "010", "000000000001")
    faxRuns = [[white1, black10, white5], [white1, black11, white4], [white1, black10, white5]]
    faxModes = [[horizontal, white1, black10, vertical], [vertical, right1, vertical], [vertical, left1, vertical]]
    faxGrey = concat [255 : replicate black 0 <> replicate (15 - black) 255 | black <- [10, 11, 10]]
    aligned n codes = let stream = concat codes in msbFirst $ map (== '1') $ stream <> replicate (negate (length stream) `mod` n) '0'
    group3 = foldl' (\stream (tag, codes) -> stream <> replicate ((4 - length stream) `mod` 8) '0' <> endOfLine <> tag <> concat codes) "" $ zip ["1", "0", "0"] $ take 1 faxRuns <> drop 1 faxModes
    group4 = concatMap concat (faxModes <> replicate 13 [vertical, vertical, vertical]) <> endOfLine <> endOfLine

tiffFirstDirectory :: ByteString -> ByteString
tiffFirstDirectory tiff = B.take 4 tiff <> offset 4 8 <> B.take (2 + 12 * field 2 directory) (B.drop directory tiff) <> B.replicate 4 0
  where
    littleEndian = B.take 2 tiff == "II"
    offset = if littleEndian then le else be
    directory = field 4 4
    field n at = foldl' (\a b -> a * 256 + fromIntegral b) 0 $ B.unpack $ (if littleEndian then B.reverse else id) $ B.take n $ B.drop at tiff

tiffFile :: ByteOrder -> (Int, Int) -> [(Int, Int, [Int])] -> [ByteString] -> ByteString
tiffFile order (offsetsTag, countsTag) entries chunks = header <> B.concat chunks <> field 2 (length tags) <> foldMap fst ifd <> field 4 0 <> foldMap snd ifd
  where
    field n v = case order of
      BigEndian -> B.reverse $ le n v
      LittleEndian -> le n v
    header = (case order of BigEndian -> "MM\0*"; LittleEndian -> "II*\0") <> field 4 ifdOffset
    ifdOffset = 8 + sum (map B.length chunks)
    tags = sortOn (\(tag, _, _) -> tag) $ (offsetsTag, 4, init $ scanl (+) 8 $ map B.length chunks) : (countsTag, 4, map B.length chunks) : entries
    ifd = snd $ mapAccumL entry (ifdOffset + 6 + 12 * length tags) tags
    entry at (tag, kind, values)
      | B.length bytes <= 4 = (at, (prefix <> bytes <> B.replicate (4 - B.length bytes) 0, B.empty))
      | otherwise = (at + B.length bytes, (prefix <> field 4 at, bytes))
      where
        bytes = BL.toStrict $ BB.toLazyByteString $ foldMap (BB.byteString . field (fromMaybe 1 $ lookup kind [(3, 2), (4, 4)])) values
        prefix = field 2 tag <> field 2 kind <> field 4 (length values)

profileTag :: ByteString -> (Int, Int, [Int])
profileTag profile = (34675, 7, map fromIntegral $ B.unpack profile)

float32Samples :: ByteOrder -> [Float] -> ByteString
float32Samples order = foldMap $ (case order of BigEndian -> be 4; LittleEndian -> le 4) . fromIntegral . castFloatToWord32

iccBytes :: ByteString -> [(ByteString, ByteString)] -> ByteString
iccBytes space tags =
  be 4 (last offsets) <> B.replicate 12 0 <> space <> "XYZ " <> B.replicate 12 0 <> "acsp" <> B.replicate 28 0 <> foldMap (be 4) [0xF6D6, 0x10000, 0xD32D] <> B.replicate 48 0
    <> be 4 (length tags) <> entries <> foldMap snd tags
  where
    offsets = scanl (+) (132 + 12 * length tags) (map (B.length . snd) tags)
    entries = mconcat [signature <> be 4 offset <> be 4 (B.length body) | ((signature, body), offset) <- zip tags offsets]

rgbProfile :: ByteString -> [(Int, Int, Int)] -> ByteString
rgbProfile curve xyz = iccBytes "RGB " $ concat [[(c <> "XYZ", "XYZ \0\0\0\0" <> foldMap (be 4) [x, y, z]), (c <> "TRC", curve)] | (c, (x, y, z)) <- zip ["r", "g", "b"] xyz]

gammaCurve :: Int -> ByteString
gammaCurve gamma = "para\0\0\0\0\0\0\0\0" <> be 4 gamma

srgbCurve :: ByteString
srgbCurve = "para\0\0\0\0\0\3\0\0" <> foldMap (be 4) [0x26669, 0xF2A7, 0xD59, 0x13D0, 0xA5B]

srgbColorants, displayP3Colorants :: [(Int, Int, Int)]
srgbColorants = [(0x6FA0, 0x38F2, 0x038F), (0x6296, 0xB789, 0x18DA), (0x24A0, 0x0F85, 0xB6C4)]
displayP3Colorants = [(0x83DF, 0x3DBF, -0x45), (0x4ABF, 0xB137, 0x0AB9), (0x2838, 0x110A, 0xC8B9)]

iccTag :: ByteString -> ByteString -> Maybe ByteString
iccTag profile signature = listToMaybe [B.take (word 8 entry) $ B.drop (word 4 entry) profile | k <- [0 .. word 128 profile - 1], let entry = B.drop (132 + 12 * k) profile, B.take 4 entry == signature]
  where
    word offset = B.foldl' (\n b -> n * 256 + fromIntegral b) 0 . B.take 4 . B.drop offset

fixedAt :: Int -> ByteString -> Double
fixedAt offset = (/ 65536) . fromIntegral . B.foldl' (\n b -> n * 256 + fromIntegral b) (0 :: Int32) . B.take 4 . B.drop offset

curveParameters :: ByteString -> Maybe [Double]
curveParameters tag = case (B.take 4 tag, B.index tag 9) of
  ("para", 0) -> Just [fixedAt 12 tag]
  ("para", 3) -> Just [fixedAt (12 + 4 * k) tag | k <- [0 .. 4]]
  _ -> Nothing

toLinear :: [Double] -> Double -> Double
toLinear = \case
  [g, a, b, c, d] -> \x -> if x >= d then (a * x + b) ** g else c * x
  ps -> (** head ps)

fromLinear :: [Double] -> Double -> Double
fromLinear = \case
  [g, a, b, c, d] -> \y -> if y >= c * d then (y ** (1 / g) - b) / a else y / c
  ps -> (** (1 / head ps))

colorantMatrix :: ByteString -> Maybe [[Double]]
colorantMatrix profile = transpose <$> mapM (fmap (\tag -> [fixedAt (8 + 4 * k) tag | k <- [0 .. 2]]) . iccTag profile) ["rXYZ", "gXYZ", "bXYZ"]

colorantValues :: ByteString -> Maybe [(Int, Int, Int)]
colorantValues profile = mapM (fmap (\tag -> let at k = round (65536 * fixedAt (8 + 4 * k) tag) in (at 0, at 1, at 2)) . iccTag profile) ["rXYZ", "gXYZ", "bXYZ"]

convertedColours :: ByteString -> ByteString -> [Word8] -> Maybe [Word8]
convertedColours source target colours
  | B.take 4 (B.drop 16 source) == "GRAY" = do
      from <- iccTag source "kTRC" >>= curveParameters
      to <- iccTag target "kTRC" >>= curveParameters
      pure [level $ fromLinear to $ toLinear from $ fromIntegral c / 255 | c <- colours]
  | otherwise = do
      from <- iccTag source "rTRC" >>= curveParameters
      to <- iccTag target "rTRC" >>= curveParameters
      toXyz <- colorantMatrix source
      fromXyz <- inverse3 <$> colorantMatrix target
      pure $ map (level . fromLinear to . max 0 . min 1) $ multiply fromXyz $ multiply toXyz [toLinear from $ fromIntegral c / 255 | c <- colours]
  where
    level v = floor (v * 255 + 0.5)
    multiply m v = [sum $ zipWith (*) row v | row <- m]

inverse3 :: [[Double]] -> [[Double]]
inverse3 m = [[cofactor j i / determinant | j <- [0 .. 2]] | i <- [0 .. 2]]
  where
    at i j = m !! (i `mod` 3) !! (j `mod` 3)
    cofactor i j = at (i + 1) (j + 1) * at (i + 2) (j + 2) - at (i + 1) (j + 2) * at (i + 2) (j + 1)
    determinant = sum [at 0 j * cofactor 0 j | j <- [0 .. 2]]

assertConverted :: String -> ByteString -> ByteString -> Samples -> Samples -> IO ()
assertConverted name source target (layout, w, h, base) (layout', w', h', actual) = do
  (layout', w', h') @?= (layout, w, h)
  let colours = if layout == "Y8" then 1 else 3
      channels = V.length base `div` (w * h)
      pixels v = [V.toList $ V.slice (i * channels) channels v | i <- [0 .. w * h - 1]]
      expected = fmap concat $ forM (pixels base) \pixel -> (<> drop colours pixel) <$> convertedColours source target (take colours pixel)
  expectedSamples <- maybe (assertFailure $ name <> ": profiles without matrices and parametric curves") pure expected
  let largest = maximum $ 0 : zipWith (\a b -> abs (fromIntegral a - fromIntegral b :: Int)) expectedSamples (V.toList actual)
  assertBool (name <> ": samples differ from the conversion by up to " <> show largest) $ largest <= 1

insertJpegSegments :: [(Word8, ByteString)] -> ByteString -> ByteString
insertJpegSegments segments jpeg = B.take app0End jpeg <> foldMap segment segments <> B.drop app0End jpeg
  where
    app0End = 4 + fromIntegral (B.index jpeg 4) * 256 + fromIntegral (B.index jpeg 5)
    segment (marker, body) = let len = B.length body + 2 in B.pack [0xFF, marker, fromIntegral (len `shiftR` 8), fromIntegral len] <> body

webpWithIcc :: ByteString -> ByteString -> ByteString
webpWithIcc profile webp = riff [B.take 8 header <> B.singleton (B.index header 8 .|. 0x20) <> B.drop 9 header, chunk "ICCP" profile, B.drop 30 webp]
  where
    header = B.take 18 $ B.drop 12 webp

basicTags :: (Int, Int) -> [Int] -> Int -> [(Int, Int, [Int])]
basicTags (w, h) sampleBits photometric = [(256, 4, [w]), (257, 4, [h]), (258, 3, sampleBits), (262, 3, [photometric]), (277, 3, [length sampleBits])]

floatTags :: (Int, Int) -> [Int] -> Int -> [(Int, Int, [Int])]
floatTags size sampleBits photometric = basicTags size sampleBits photometric <> [(339, 3, map (const 3) sampleBits)]

rgbTags :: [(Int, Int, [Int])]
rgbTags = basicTags (3, 2) [8, 8, 8] 2

rgbSamples :: [Word8]
rgbSamples = [10, 20 .. 180]

strips, tiles :: (Int, Int)
strips = (273, 279)
tiles = (324, 325)

opaque :: [Word8] -> [Word8]
opaque (r : g : b : rest) = r : g : b : 255 : opaque rest
opaque _ = []

lzwLiterals :: [Word8] -> ByteString
lzwLiterals values = msbFirst $ concat [[testBit code k | k <- [8, 7 .. 0]] | code <- 256 : map fromIntegral values <> [257 :: Int]]

msbFirst :: [Bool] -> ByteString
msbFirst stream = B.pack [octet $ drop i stream | i <- [0, 8 .. length stream - 1]]
  where
    octet = foldl' (\byte bit -> byte * 2 + fromIntegral (fromEnum bit)) 0 . take 8 . (<> repeat False)
